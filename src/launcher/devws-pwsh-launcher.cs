// DevWS stable scheduled-task PowerShell launcher.
//
// Scheduled tasks never reference a versioned PowerShell package path. This
// administrator-protected executable resolves the highest trusted PowerShell
// 7+ installation at execution time and starts the protected worker with it.
//
// Security properties:
//   - only candidates under Program Files / Program Files (x86) / System32
//     named pwsh.exe with file version major >= 7 are accepted;
//   - the worker argument must be a .ps1 under this launcher's privileged
//     workers directory;
//   - no PATH lookup, execution alias, environment override or versioned task
//     binding is used in normal mode;
//   - --resolve-only exists for diagnostics/resilience tests and never starts
//     a process. --test-root is honored only with --resolve-only and is not a
//     normal execution path.
//
// Build: csc.exe /target:exe /optimize+ (see Install-DevWSPwshLauncher).

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;

[assembly: System.Reflection.AssemblyTitle("DevWS.PwshLauncher")]
[assembly: System.Reflection.AssemblyDescription("Stable DevWS privileged PowerShell launcher")]
[assembly: System.Reflection.AssemblyVersion("1.0.0.0")]
[assembly: System.Reflection.AssemblyFileVersion("1.0.0.0")]

internal static class Program
{
    private const uint CREATE_NO_WINDOW = 0x08000000;
    private const uint CREATE_UNICODE_ENVIRONMENT = 0x00000400;
    private const int ErrorFileNotFound = 2;
    private const int ResolveFailureExit = 69;
    private const int UsageFailureExit = 64;
    private const int WorkerFailureExit = 66;

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct STARTUPINFO
    {
        public int cb;
        public string lpReserved;
        public string lpDesktop;
        public string lpTitle;
        public int dwX;
        public int dwY;
        public int dwXSize;
        public int dwYSize;
        public int dwXCountChars;
        public int dwYCountChars;
        public int dwFillAttribute;
        public int dwFlags;
        public short wShowWindow;
        public short cbReserved2;
        public IntPtr lpReserved2;
        public IntPtr hStdInput;
        public IntPtr hStdOutput;
        public IntPtr hStdError;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct PROCESS_INFORMATION
    {
        public IntPtr hProcess;
        public IntPtr hThread;
        public uint dwProcessId;
        public uint dwThreadId;
    }

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool CreateProcessW(
        string lpApplicationName,
        StringBuilder lpCommandLine,
        IntPtr lpProcessAttributes,
        IntPtr lpThreadAttributes,
        bool bInheritHandles,
        uint dwCreationFlags,
        IntPtr lpEnvironment,
        string lpCurrentDirectory,
        ref STARTUPINFO lpStartupInfo,
        out PROCESS_INFORMATION lpProcessInformation);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint WaitForSingleObject(IntPtr hHandle, uint dwMilliseconds);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetExitCodeProcess(IntPtr hProcess, out uint lpExitCode);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern IntPtr CreateJobObject(IntPtr lpJobAttributes, string lpName);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetInformationJobObject(IntPtr hJob, int jobObjectInformationClass, IntPtr lpJobObjectInformation, uint cbJobObjectInformationLength);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool AssignProcessToJobObject(IntPtr hJob, IntPtr hProcess);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool TerminateProcess(IntPtr hProcess, uint uExitCode);

    [StructLayout(LayoutKind.Sequential)]
    private struct IO_COUNTERS
    {
        public ulong ReadOperationCount;
        public ulong WriteOperationCount;
        public ulong OtherOperationCount;
        public ulong ReadTransferCount;
        public ulong WriteTransferCount;
        public ulong OtherTransferCount;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct JOBOBJECT_BASIC_LIMIT_INFORMATION
    {
        public long PerProcessUserTimeLimit;
        public long PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize;
        public UIntPtr MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass;
        public uint SchedulingClass;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION
    {
        public JOBOBJECT_BASIC_LIMIT_INFORMATION BasicLimitInformation;
        public IO_COUNTERS IoInfo;
        public UIntPtr ProcessMemoryLimit;
        public UIntPtr JobMemoryLimit;
        public UIntPtr PeakProcessMemoryUsed;
        public UIntPtr PeakJobMemoryUsed;
    }

    private const int JobObjectExtendedLimitInformation = 9;
    private const uint JobObjectLimitKillOnJobClose = 0x00002000;
    private const uint JobObjectLimitSilentBreakawayOk = 0x00001000;

    private sealed class Candidate
    {
        public string Path;
        public Version Version;
        public bool Preview;
    }

    private static string[] TrustedRoots()
    {
        var roots = new List<string>();

        foreach (var folder in new[]
        {
            Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles),
            Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "System32")
        })
        {
            if (!string.IsNullOrWhiteSpace(folder))
            {
                roots.Add(Path.GetFullPath(folder).TrimEnd('\\'));
            }
        }

        return roots.Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
    }

    private static bool IsUnderRoot(string path, string root)
    {
        var fullPath = Path.GetFullPath(path);
        var fullRoot = Path.GetFullPath(root).TrimEnd('\\');

        return fullPath.Equals(fullRoot, StringComparison.OrdinalIgnoreCase) ||
            fullPath.StartsWith(fullRoot + "\\", StringComparison.OrdinalIgnoreCase);
    }

    private static bool IsTrusted(string path, IEnumerable<string> roots)
    {
        if (string.IsNullOrWhiteSpace(path) || !Path.IsPathRooted(path))
        {
            return false;
        }

        string full;

        try
        {
            full = Path.GetFullPath(path);
        }
        catch
        {
            return false;
        }

        if (!string.Equals(Path.GetFileName(full), "pwsh.exe", StringComparison.OrdinalIgnoreCase) ||
            !File.Exists(full))
        {
            return false;
        }

        if (!roots.Any(root => IsUnderRoot(full, root)))
        {
            return false;
        }

        try
        {
            var info = FileVersionInfo.GetVersionInfo(full);
            var major = Math.Max(info.FileMajorPart, info.ProductMajorPart);
            return major >= 7;
        }
        catch
        {
            return false;
        }
    }

    private static Version ReadVersion(string path)
    {
        try
        {
            var info = FileVersionInfo.GetVersionInfo(path);
            var major = Math.Max(info.FileMajorPart, info.ProductMajorPart);
            var minor = Math.Max(info.FileMinorPart, info.ProductMinorPart);
            var build = Math.Max(info.FileBuildPart, info.ProductBuildPart);
            var revision = Math.Max(info.FilePrivatePart, info.ProductPrivatePart);

            if (major >= 7)
            {
                return new Version(major, minor, build, revision);
            }
        }
        catch
        {
        }

        var match = Regex.Match(path, @"Microsoft\.PowerShell(?:-Preview)?_([0-9]+(?:\.[0-9]+){1,3})_", RegexOptions.IgnoreCase);

        if (match.Success)
        {
            Version parsed;

            if (Version.TryParse(match.Groups[1].Value, out parsed) && parsed.Major >= 7)
            {
                return parsed;
            }
        }

        return null;
    }

    private static Candidate ResolvePowerShell(out IReadOnlyList<string> searched)
    {
        var roots = TrustedRoots();
        var programFiles = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
        var systemRoot = Environment.GetFolderPath(Environment.SpecialFolder.Windows);
        var paths = new List<string>();

        if (!string.IsNullOrWhiteSpace(programFiles))
        {
            paths.Add(Path.Combine(programFiles, "PowerShell", "7", "pwsh.exe"));
            paths.Add(Path.Combine(programFiles, "PowerShell", "7-preview", "pwsh.exe"));
        }

        if (!string.IsNullOrWhiteSpace(systemRoot))
        {
            paths.Add(Path.Combine(systemRoot, "System32", "pwsh.exe"));
        }

        if (!string.IsNullOrWhiteSpace(programFiles))
        {
            var windowsApps = Path.Combine(programFiles, "WindowsApps");

            if (Directory.Exists(windowsApps))
            {
                try
                {
                    paths.AddRange(Directory.EnumerateDirectories(windowsApps, "Microsoft.PowerShell*", SearchOption.TopDirectoryOnly));
                }
                catch
                {
                }
            }
        }

        var packagePaths = new List<string>();

        foreach (var path in paths)
        {
            if (Directory.Exists(path) && Regex.IsMatch(Path.GetFileName(path), @"^Microsoft\.PowerShell(?:-Preview)?_[0-9]+(?:\.[0-9]+){1,3}_(?:x64|neutral)__8wekyb3d8bbwe$", RegexOptions.IgnoreCase))
            {
                packagePaths.Add(Path.Combine(path, "pwsh.exe"));
            }
            else
            {
                packagePaths.Add(path);
            }
        }

        var valid = new List<Candidate>();

        foreach (var path in packagePaths.Distinct(StringComparer.OrdinalIgnoreCase))
        {
            if (!IsTrusted(path, roots))
            {
                continue;
            }

            var version = ReadVersion(path);

            if (version == null)
            {
                continue;
            }

            valid.Add(new Candidate
            {
                Path = Path.GetFullPath(path),
                Version = version,
                Preview = Path.GetFileName(Path.GetDirectoryName(path)).IndexOf("Preview", StringComparison.OrdinalIgnoreCase) >= 0
            });
        }

        searched = packagePaths.Distinct(StringComparer.OrdinalIgnoreCase).ToArray();

        return valid
            .OrderByDescending(candidate => candidate.Version)
            .ThenBy(candidate => candidate.Preview)
            .ThenBy(candidate => candidate.Path, StringComparer.OrdinalIgnoreCase)
            .FirstOrDefault();
    }

    private static Candidate ResolvePowerShellFromTestRoot(string root)
    {
        var candidates = new List<Candidate>();

        if (string.IsNullOrWhiteSpace(root) || !Directory.Exists(root))
        {
            return null;
        }

        foreach (var package in Directory.EnumerateDirectories(root, "Microsoft.PowerShell*", SearchOption.TopDirectoryOnly))
        {
            var path = Path.Combine(package, "pwsh.exe");

            if (!File.Exists(path))
            {
                continue;
            }

            var version = ReadVersion(path);

            if (version == null)
            {
                continue;
            }

            candidates.Add(new Candidate
            {
                Path = Path.GetFullPath(path),
                Version = version,
                Preview = Path.GetFileName(package).IndexOf("Preview", StringComparison.OrdinalIgnoreCase) >= 0
            });
        }

        return candidates
            .OrderByDescending(candidate => candidate.Version)
            .ThenBy(candidate => candidate.Preview)
            .ThenBy(candidate => candidate.Path, StringComparer.OrdinalIgnoreCase)
            .FirstOrDefault();
    }

    private static string Quote(string value)
    {
        return "\"" + value.Replace("\"", "\\\"") + "\"";
    }

    private static int Main(string[] args)
    {
        if (args.Length >= 1 && string.Equals(args[0], "--resolve-only", StringComparison.OrdinalIgnoreCase))
        {
            Candidate candidate;
            IReadOnlyList<string> searched;

            if (args.Length >= 3 && string.Equals(args[1], "--test-root", StringComparison.OrdinalIgnoreCase))
            {
                candidate = ResolvePowerShellFromTestRoot(args[2]);
                searched = new[] { args[2] };
            }
            else
            {
                candidate = ResolvePowerShell(out searched);
            }

            if (candidate == null)
            {
                Console.Error.WriteLine("No trusted PowerShell 7+ installation found. Searched: " + string.Join(", ", searched));
                return ResolveFailureExit;
            }

            Console.Out.WriteLine(candidate.Path);
            return 0;
        }

        if (args.Length < 1)
        {
            Console.Error.WriteLine("Usage: DevWS.PwshLauncher.exe <worker.ps1> | --resolve-only [--test-root <dir>]");
            return UsageFailureExit;
        }

        var worker = Path.GetFullPath(args[0]);
        var launcherRoot = Path.GetFullPath(Path.Combine(AppDomain.CurrentDomain.BaseDirectory, ".."));
        var workerRoot = Path.Combine(launcherRoot, "workers");
        var expectedPrefix = workerRoot.TrimEnd('\\') + "\\";

        if (!File.Exists(worker) || !worker.StartsWith(expectedPrefix, StringComparison.OrdinalIgnoreCase) ||
            !string.Equals(Path.GetExtension(worker), ".ps1", StringComparison.OrdinalIgnoreCase))
        {
            Console.Error.WriteLine("Refusing worker path outside the protected workers directory: " + worker);
            return WorkerFailureExit;
        }

        Candidate pwsh;
        IReadOnlyList<string> searchPaths;
        pwsh = ResolvePowerShell(out searchPaths);

        if (pwsh == null)
        {
            Console.Error.WriteLine("No trusted PowerShell 7+ installation found. Searched: " + string.Join(", ", searchPaths));
            return ResolveFailureExit;
        }

        var commandLine = new StringBuilder();
        commandLine.Append(Quote(pwsh.Path));
        commandLine.Append(" -NoProfile -WindowStyle Hidden -File ");
        commandLine.Append(Quote(worker));

        for (var index = 1; index < args.Length; index++)
        {
            commandLine.Append(' ');
            commandLine.Append(Quote(args[index]));
        }

        var startup = new STARTUPINFO();
        startup.cb = Marshal.SizeOf(typeof(STARTUPINFO));
        PROCESS_INFORMATION process;
        var created = CreateProcessW(
            pwsh.Path,
            commandLine,
            IntPtr.Zero,
            IntPtr.Zero,
            false,
            CREATE_UNICODE_ENVIRONMENT | CREATE_NO_WINDOW,
            IntPtr.Zero,
            Path.GetDirectoryName(worker),
            ref startup,
            out process);

        if (!created)
        {
            var error = Marshal.GetLastWin32Error();
            Console.Error.WriteLine("Could not start the trusted PowerShell worker (Win32 " + error + "): " + pwsh.Path);
            return ResolveFailureExit;
        }

        var job = CreateJobObject(IntPtr.Zero, null);

        if (job == IntPtr.Zero)
        {
            var error = Marshal.GetLastWin32Error();
            TerminateProcess(process.hProcess, 1);
            CloseHandle(process.hThread);
            CloseHandle(process.hProcess);
            Console.Error.WriteLine("Could not create the worker job object (Win32 " + error + ").");
            return ResolveFailureExit;
        }

        var extended = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION();
        // Kill the worker with the launcher (a stopped task must not leave an
        // orphan worker holding the pipe), but let processes the worker starts
        // break away: a one-shot reset worker launches user-facing Windows
        // Terminal windows that must outlive the worker.
        extended.BasicLimitInformation.LimitFlags = JobObjectLimitKillOnJobClose | JobObjectLimitSilentBreakawayOk;
        var size = Marshal.SizeOf(typeof(JOBOBJECT_EXTENDED_LIMIT_INFORMATION));
        var buffer = Marshal.AllocHGlobal(size);

        try
        {
            Marshal.StructureToPtr(extended, buffer, false);

            if (!SetInformationJobObject(job, JobObjectExtendedLimitInformation, buffer, (uint)size) ||
                !AssignProcessToJobObject(job, process.hProcess))
            {
                var error = Marshal.GetLastWin32Error();
                TerminateProcess(process.hProcess, 1);
                CloseHandle(process.hThread);
                CloseHandle(process.hProcess);
                CloseHandle(job);
                Console.Error.WriteLine("Could not bind the worker to its lifecycle job (Win32 " + error + "); the worker was stopped.");
                return ResolveFailureExit;
            }
        }
        finally
        {
            Marshal.FreeHGlobal(buffer);
        }

        try
        {
            WaitForSingleObject(process.hProcess, 0xFFFFFFFF);
            uint exitCode;

            if (!GetExitCodeProcess(process.hProcess, out exitCode))
            {
                exitCode = 1;
            }

            return unchecked((int)exitCode);
        }
        finally
        {
            if (process.hThread != IntPtr.Zero) CloseHandle(process.hThread);
            if (process.hProcess != IntPtr.Zero) CloseHandle(process.hProcess);
            CloseHandle(job);
        }
    }
}
