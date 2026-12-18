// Setup.cs - "StartVR.exe", the ONE file you give to a PC.
//
// Built by tools\Publish-Update.ps1: the release zip is embedded as the resource
// "kit.zip", the ready-made Start VR app as "app.exe", and __VERSION__ is replaced
// with the kit version.
// Double-click:
//   - Start VR not installed (or older than this file): shows a small
//     "Getting Start VR ready..." window, unpacks the kit to %TEMP%, puts the app in
//     the install folder ("Start VR.exe") and lets THE APP run the kit's
//     Start-VR.ps1 -Install (/runinstall; it makes the "Start VR" icon and the
//     Settings > Apps entry). This file never starts PowerShell itself (only if it was
//     built without app.exe). Then it opens the app.
//   - Already installed (same or newer): just opens the Start VR app.
// So the same file can be used every time.
//
// Options (tests / helpers): /quiet (no windows)  /nolaunch  /installdir <dir>  /shortcutdir <dir>
// KEEP C# 5 COMPATIBLE AND PURE ASCII.

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.IO.Compression;
using System.Reflection;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Windows.Forms;

[assembly: AssemblyTitle("Start VR")]
[assembly: AssemblyProduct("Start VR")]
[assembly: AssemblyFileVersion("__VERSION__")]
[assembly: AssemblyVersion("__VERSION__")]

static class StartVRSetup
{
    const string Title = "Start VR";
    static string installDir, shortcutDir, log = "";
    static bool quiet;

    [STAThread]
    static int Main(string[] args)
    {
        bool launch = true;
        for (int i = 0; i < args.Length; i++)
        {
            string x = args[i].ToLowerInvariant();
            if (x == "/quiet") quiet = true;
            else if (x == "/nolaunch") launch = false;
            else if (x == "/installdir" && i + 1 < args.Length) installDir = args[++i];
            else if (x == "/shortcutdir" && i + 1 < args.Length) shortcutDir = args[++i];
        }
        if (installDir == null) installDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "StartVR");
        string app = Path.Combine(installDir, "Start VR.exe");

        Version mine = Norm(Assembly.GetExecutingAssembly().GetName().Version), have = Installed();
        if (have != null && have >= mine && File.Exists(app))
        {
            if (launch) Open(app);
            return 0;
        }

        Application.EnableVisualStyles();
        bool ok = false;
        if (quiet) ok = Install();
        else
        {
            Form f = Splash(have == null ? "Getting Start VR ready..." : "Updating Start VR...");
            Thread t = new Thread(delegate() { ok = Install(); try { f.BeginInvoke(new MethodInvoker(f.Close)); } catch { } });
            t.IsBackground = true;
            f.Shown += delegate { t.Start(); };
            Application.Run(f);
            t.Join();
        }
        SaveLog();
        if (!ok || !File.Exists(Path.Combine(installDir, "Start-VR.ps1")))
        {
            Show("Start VR could not be installed on this PC.\n\n" + Problems() + "A log was saved in " + Path.Combine(installDir, "logs") + ".");
            return 1;
        }
        if (!File.Exists(app))
        {
            Show("Start VR was installed, but its app could not be built on this PC. The \"Start VR\" icon on the desktop still works.\n\nA log was saved in " + Path.Combine(installDir, "logs") + ".");
            return 0;
        }
        if (launch) Open(app);
        return 0;
    }

    static Version Installed()
    {
        try
        {
            Match m = Regex.Match(File.ReadAllText(Path.Combine(installDir, "Start-VR.ps1")), @"\$StartVRVersion\s*=\s*'([\d.]+)'");
            if (m.Success) return Norm(new Version(m.Groups[1].Value));
        }
        catch { }
        return null;
    }

    // "1.3.0" and "1.3.0.0" must compare equal (missing parts are -1 in System.Version)
    static Version Norm(Version v) { return new Version(v.Major, v.Minor, Math.Max(v.Build, 0), Math.Max(v.Revision, 0)); }

    static void Open(string app)
    {
        try { ProcessStartInfo p = new ProcessStartInfo(app); p.WorkingDirectory = installDir; p.UseShellExecute = true; Process.Start(p); }
        catch (Exception ex) { Show("Could not open Start VR: " + ex.Message); }
    }

    static Form Splash(string text)
    {
        Form f = new Form();
        f.AutoScaleMode = AutoScaleMode.Dpi;
        f.Text = Title; f.FormBorderStyle = FormBorderStyle.FixedDialog; f.MaximizeBox = false; f.MinimizeBox = false;
        f.StartPosition = FormStartPosition.CenterScreen; f.ClientSize = new Size(420, 150); f.BackColor = Color.White; f.ShowIcon = false;
        Label l = new Label(); l.Text = text; l.Font = new Font("Segoe UI", 15f, FontStyle.Bold); l.AutoSize = true; l.Location = new Point(24, 24);
        Label s = new Label(); s.Text = "This only takes a moment."; s.Font = new Font("Segoe UI", 11f); s.ForeColor = Color.FromArgb(92, 100, 112);
        s.AutoSize = true; s.Location = new Point(26, 62);
        ProgressBar b = new ProgressBar(); b.Style = ProgressBarStyle.Marquee; b.MarqueeAnimationSpeed = 30; b.SetBounds(26, 100, 368, 14);
        f.Controls.Add(l); f.Controls.Add(s); f.Controls.Add(b);
        return f;
    }

    static bool Install()
    {
        string tmp = Path.Combine(Path.GetTempPath(), "StartVR-setup-" + Guid.NewGuid().ToString("N").Substring(0, 8));
        try
        {
            Extract(tmp);
            string script = Path.Combine(tmp, "StartVR", "Start-VR.ps1");
            byte[] app = ReadResource("app.exe");
            if (app != null)
            {
                string exe = PutApp(app);
                string logFile = Path.Combine(tmp, "install.log");
                string args = "/runinstall \"" + script + "\" /log \"" + logFile + "\"";
                if (shortcutDir != null) args += " /shortcutdir \"" + shortcutDir + "\"";
                ProcessStartInfo r = new ProcessStartInfo(exe, args);
                r.UseShellExecute = false; r.WorkingDirectory = installDir;
                Process rp = Process.Start(r);
                rp.WaitForExit();
                log = File.Exists(logFile) ? File.ReadAllText(logFile) : "(the installer wrote no log, exit code " + rp.ExitCode + ")";
                return File.Exists(Path.Combine(installDir, "Start-VR.ps1"));
            }
            // built without the app (old publisher): run the installer directly
            string a = "-NoProfile -ExecutionPolicy Bypass -File \"" + script + "\" -Install -NoUpdate -InstallDir \"" + installDir + "\"";
            if (shortcutDir != null) a += " -ShortcutDir \"" + shortcutDir + "\"";
            string ps = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), @"WindowsPowerShell\v1.0\powershell.exe");
            ProcessStartInfo psi = new ProcessStartInfo(ps, a);
            psi.UseShellExecute = false; psi.CreateNoWindow = true;
            psi.RedirectStandardOutput = true; psi.RedirectStandardError = true;
            Process p = Process.Start(psi);
            StringBuilder err = new StringBuilder();
            p.ErrorDataReceived += delegate(object s, DataReceivedEventArgs e) { if (e.Data != null) lock (err) err.AppendLine(e.Data); };
            p.BeginErrorReadLine();
            string output = p.StandardOutput.ReadToEnd();
            p.WaitForExit();
            lock (err) log = output + err.ToString();
            return File.Exists(Path.Combine(installDir, "Start-VR.ps1"));
        }
        catch (Exception ex) { log += "\r\n" + ex; return false; }
        finally { try { if (Directory.Exists(tmp)) Directory.Delete(tmp, true); } catch { } }
    }

    static byte[] ReadResource(string name)
    {
        using (Stream s = Assembly.GetExecutingAssembly().GetManifestResourceStream(name))
        {
            if (s == null) return null;
            MemoryStream m = new MemoryStream(); s.CopyTo(m); return m.ToArray();
        }
    }

    // Writes the ready-made app as <install>\Start VR.exe. An open (running) copy can't be
    // overwritten but can be renamed: it is moved aside and removed by the next install.
    static string PutApp(byte[] app)
    {
        Directory.CreateDirectory(installDir);
        string exe = Path.Combine(installDir, "Start VR.exe");
        if (File.Exists(exe))
        {
            try { File.Delete(exe); }
            catch { File.Move(exe, exe + ".old-" + DateTime.Now.Ticks); }
        }
        File.WriteAllBytes(exe, app);
        return exe;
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

    // Lines the installer marked as problems ("[!!] ..."), for the error message.
    static string Problems()
    {
        List<string> list = new List<string>();
        foreach (string raw in log.Split('\n'))
        {
            string l = raw.Trim();
            if (!l.StartsWith("[!!]")) continue;
            l = l.Substring(4).Trim();
            if (l.Length > 0 && !list.Contains(l)) list.Add(l);
        }
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < list.Count && i < 6; i++) sb.Append(" - ").Append(list[i]).Append('\n');
        if (sb.Length > 0) sb.Append('\n');
        return sb.ToString();
    }

    static void SaveLog()
    {
        try
        {
            string d = Path.Combine(installDir, "logs");
            Directory.CreateDirectory(d);
            File.WriteAllText(Path.Combine(d, "setup-" + DateTime.Now.ToString("yyyy-MM-dd_HH-mm-ss") + ".log"), log);
        }
        catch { }
    }

    static void Show(string text)
    {
        if (quiet) { Console.WriteLine(text); return; }
        MessageBox.Show(text, Title, MessageBoxButtons.OK, MessageBoxIcon.Warning);
    }
}
