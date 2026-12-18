// Launcher.cs - the small .exe files behind the Start VR icons.
//
// Compiled ON EACH PC by Start-VR.ps1 -Install (Build-Launchers), so the
// .exe files never come from the internet and Windows does not warn about
// them. One program, copied under several names; the file name decides what
// it does:
//   Start VR.exe            -> Start-VR.ps1
//   Restart VR.exe          -> Start-VR.ps1 -Restart
//   Check VR Setup.exe      -> Start-VR.ps1 -CheckOnly
//   Debug VR.exe            -> Debug-VR.ps1
//   Update Start VR.exe     -> Update-StartVR.ps1
//   Uninstall Start VR.exe  -> Start-VR.ps1 -Uninstall
// Extra command-line arguments are passed on (e.g. "Debug VR.exe" -Simulate).
// KEEP C# 5 COMPATIBLE AND PURE ASCII.

using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;

[assembly: AssemblyTitle("Start VR")]
[assembly: AssemblyProduct("Start VR")]

static class StartVRLauncher
{
    static int Main(string[] args)
    {
        string exe = Assembly.GetExecutingAssembly().Location;
        string dir = Path.GetDirectoryName(exe);
        string name = Path.GetFileNameWithoutExtension(exe).ToLowerInvariant();
        string script = "Start-VR.ps1", extra = "", title = "Start VR";
        bool alwaysPause = false;
        switch (name)
        {
            case "start vr": break;
            case "restart vr": extra = " -Restart"; title = "Restart VR"; break;
            case "check vr setup": extra = " -CheckOnly"; title = "Check VR Setup"; alwaysPause = true; break;
            case "debug vr": script = "Debug-VR.ps1"; title = "Debug VR"; alwaysPause = true; break;
            case "update start vr": script = "Update-StartVR.ps1"; title = "Update Start VR"; alwaysPause = true; break;
            case "uninstall start vr": extra = " -Uninstall"; title = "Uninstall Start VR"; alwaysPause = true; break;
            default:
                Console.WriteLine("This launcher does not know what to do as '" + name + "'.");
                Pause();
                return 1;
        }
        try { Console.Title = title; } catch { }

        string path = Path.Combine(dir, script);
        if (!File.Exists(path))
        {
            Console.WriteLine("Start VR files are missing (" + script + "). Please install Start VR again.");
            Pause();
            return 1;
        }

        string a = "-NoProfile -ExecutionPolicy Bypass -File \"" + path + "\"" + extra;
        foreach (string x in args) a += " " + Quote(x);

        int code;
        try
        {
            ProcessStartInfo psi = new ProcessStartInfo("powershell.exe", a);
            psi.UseShellExecute = false;
            psi.WorkingDirectory = dir;
            Process p = Process.Start(psi);
            p.WaitForExit();
            code = p.ExitCode;
        }
        catch (Exception ex)
        {
            Console.WriteLine("Could not start Windows PowerShell: " + ex.Message);
            Pause();
            return 1;
        }

        if (alwaysPause || code != 0) Pause();
        if (name == "uninstall start vr" && code == 0) DeleteSelfLater(exe);
        return code;
    }

    static string Quote(string s)
    {
        if (s.Length > 0 && s.IndexOf(' ') < 0 && s.IndexOf('"') < 0) return s;
        return "\"" + s.Replace("\"", "\\\"") + "\"";
    }

    static void Pause()
    {
        try
        {
            if (Console.IsInputRedirected) return;
            Console.WriteLine();
            Console.Write("Press any key to close this window...");
            Console.ReadKey(true);
        }
        catch { }
    }

    // The uninstaller cannot delete the .exe that is running it; remove it a moment after it exits.
    static void DeleteSelfLater(string exe)
    {
        try
        {
            ProcessStartInfo psi = new ProcessStartInfo("cmd.exe",
                "/c ping 127.0.0.1 -n 3 >nul & del /f /q \"" + exe + "\"");
            psi.CreateNoWindow = true;
            psi.UseShellExecute = false;
            Process.Start(psi);
        }
        catch { }
    }
}
