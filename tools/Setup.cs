// Setup.cs - "StartVR-Setup.exe", the one file you give to a new PC.
//
// Built by tools\Publish-Update.ps1: the release zip is embedded as the
// resource "kit.zip" and __VERSION__ is replaced with the kit version.
// On double-click it unpacks the kit to a temp folder, runs
// Start-VR.ps1 -Install (hidden), shows ONE friendly message, and deletes
// the temp folder. Everything else (shortcuts, launchers, Apps & features
// entry) is done by the installer itself.
//
// Options (for tests / helpers): /quiet  /installdir <dir>  /shortcutdir <dir>
// KEEP C# 5 COMPATIBLE AND PURE ASCII.

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Reflection;
using System.Text;
using System.Windows.Forms;

[assembly: AssemblyTitle("Start VR Setup")]
[assembly: AssemblyProduct("Start VR")]
[assembly: AssemblyFileVersion("__VERSION__")]
[assembly: AssemblyVersion("__VERSION__")]

static class StartVRSetup
{
    const string Title = "Start VR Setup";

    [STAThread]
    static int Main(string[] args)
    {
        bool quiet = false; string installDir = null, shortcutDir = null;
        for (int i = 0; i < args.Length; i++)
        {
            string x = args[i].ToLowerInvariant();
            if (x == "/quiet") quiet = true;
            else if (x == "/installdir" && i + 1 < args.Length) installDir = args[++i];
            else if (x == "/shortcutdir" && i + 1 < args.Length) shortcutDir = args[++i];
        }
        if (installDir == null) installDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "StartVR");

        string tmp = Path.Combine(Path.GetTempPath(), "StartVR-setup-" + Guid.NewGuid().ToString("N").Substring(0, 8));
        try
        {
            Extract(tmp);
            string script = Path.Combine(tmp, "StartVR", "Start-VR.ps1");
            string a = "-NoProfile -ExecutionPolicy Bypass -File \"" + script + "\" -Install -NoUpdate -InstallDir \"" + installDir + "\"";
            if (shortcutDir != null) a += " -ShortcutDir \"" + shortcutDir + "\"";

            ProcessStartInfo psi = new ProcessStartInfo("powershell.exe", a);
            psi.UseShellExecute = false; psi.CreateNoWindow = true;
            psi.RedirectStandardOutput = true; psi.RedirectStandardError = true;
            Process p = Process.Start(psi);
            StringBuilder err = new StringBuilder();
            p.ErrorDataReceived += delegate(object s, DataReceivedEventArgs e) { if (e.Data != null) lock (err) err.AppendLine(e.Data); };
            p.BeginErrorReadLine();
            string output = p.StandardOutput.ReadToEnd();
            p.WaitForExit();
            output += err.ToString();
            SaveLog(installDir, output);

            bool installed = File.Exists(Path.Combine(installDir, "Start-VR.ps1"));
            if (!installed)
            {
                Show(quiet, "Start VR could not be installed on this PC.\n\n" + Problems(output, 6) +
                     "\nA log was saved in " + Path.Combine(installDir, "logs") + ".", MessageBoxIcon.Error);
                return 1;
            }
            string probs = Problems(output, 5);
            string msg = "Start VR is installed.\n\nTo play: switch on the base stations, the headset and the controllers, " +
                         "then double-click \"Start VR\" on your desktop.";
            if (probs.Length > 0)
                msg += "\n\nSome things on this PC need attention:\n" + probs + "\nStart VR fixes what it can by itself each time you start it.";
            Show(quiet, msg, probs.Length > 0 ? MessageBoxIcon.Warning : MessageBoxIcon.Information);
            return 0;
        }
        catch (Exception ex)
        {
            Show(quiet, "Start VR could not be installed:\n\n" + ex.Message, MessageBoxIcon.Error);
            return 1;
        }
        finally
        {
            try { if (Directory.Exists(tmp)) Directory.Delete(tmp, true); } catch { }
        }
    }

    static void Extract(string dest)
    {
        string root = Path.GetFullPath(dest) + Path.DirectorySeparatorChar;
        using (Stream s = Assembly.GetExecutingAssembly().GetManifestResourceStream("kit.zip"))
        using (ZipArchive zip = new ZipArchive(s, ZipArchiveMode.Read))
        {
            foreach (ZipArchiveEntry e in zip.Entries)
            {
                if (e.FullName.EndsWith("/")) continue;
                string full = Path.GetFullPath(Path.Combine(dest, e.FullName.Replace('/', Path.DirectorySeparatorChar)));
                if (!full.StartsWith(root, StringComparison.OrdinalIgnoreCase)) throw new InvalidDataException("Bad entry in setup: " + e.FullName);
                Directory.CreateDirectory(Path.GetDirectoryName(full));
                using (Stream i = e.Open()) using (FileStream o = File.Create(full)) i.CopyTo(o);
            }
        }
    }

    // Lines the installer marked as problems ("[!!] ..."), in plain text.
    static string Problems(string output, int max)
    {
        List<string> list = new List<string>();
        foreach (string raw in output.Split('\n'))
        {
            string l = raw.Trim();
            if (!l.StartsWith("[!!]")) continue;   // not the "(see [!!] above)" summary line
            l = l.Substring(4).Trim();
            if (l.Length > 0 && !list.Contains(l)) list.Add(l);
        }
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < list.Count && i < max; i++) sb.Append(" - ").Append(list[i]).Append('\n');
        if (list.Count > max) sb.Append(" - ...and ").Append(list.Count - max).Append(" more (open \"Check VR Setup\" in the Start menu)\n");
        return sb.ToString();
    }

    static void SaveLog(string installDir, string text)
    {
        try
        {
            string d = Path.Combine(installDir, "logs");
            Directory.CreateDirectory(d);
            File.WriteAllText(Path.Combine(d, "setup-" + DateTime.Now.ToString("yyyy-MM-dd_HH-mm-ss") + ".log"), text);
        }
        catch { }
    }

    static void Show(bool quiet, string text, MessageBoxIcon icon)
    {
        if (quiet) { Console.WriteLine(text); return; }
        MessageBox.Show(text, Title, MessageBoxButtons.OK, icon);
    }
}
