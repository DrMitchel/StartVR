// StartVRApp.cs - the "Start VR" app: the ONE thing the player uses.
//
//   Home:        big "Start VR" button, plain status, problems as cards with a
//                "Fix" button each + "Fix all". NOTHING is fixed without a click.
//   Something's wrong?  troubleshooter: equipment (headset, hands, trackers,
//                base stations, batteries), programs, settings - each with a
//                plain explanation and, where possible, a Fix button.
//   Tracking check: the live tracking view (the Debug VR simple view) inside the
//                app: status, device chips, top-down picture, "It just glitched!",
//                "Check for reflections", "Finish" (saves a report).
//   During play: problems found by the watchdog (live-issues.json) and by the
//                live device monitor show up as cards + a Windows notification
//                + a flashing taskbar button. It never steals focus from a game
//                (only a SteamVR crash brings the window to the front).
//
// Built ONCE by tools\Publish-Update.ps1 together with debug\TrackingProbe.cs and shipped
// as StartVR-App-vX.Y.Z.exe: every PC runs the exact same file (its SHA-256 is pinned in
// launcher\app-release.txt inside the signed update), so antivirus can recognise it.
// Fallback only: Start-VR.ps1 -Install compiles it on the PC (Build-Launchers).
// All real work is done by the scripts next to it (Start-VR.ps1, Debug-VR.ps1,
// Update-StartVR.ps1), run hidden; this file is only the user interface.
// The tracking reader (StartVRDebug.Probe) is read-only (OpenVR "Background" app).
//
// Command line: /uninstall [/quiet] [/shortcutdir <dir>]   (Settings > Apps): hands over to
//                   Start-VR.ps1 -Uninstall -WaitForPid and exits, so this file can be removed
//               /runinstall <kit>\Start-VR.ps1 /log <file> [/shortcutdir <dir>]   used by
//                   StartVR.exe (tools\Setup.cs) after it put this app in place: runs the
//                   kit's installer for this folder, writes its output to <file>, exit code
//               /notify      started minimized by the watchdog (no focus)
//               /demo        tracking check with pretend devices
//               /autotest <dir>  self-test: visits every page, saves screenshots
//                                + results.txt in <dir>, then exits (tests only)
// KEEP C# 5 COMPATIBLE (PowerShell 5.1 / .NET Framework compiler) AND PURE ASCII.

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Globalization;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Windows.Forms;
using StartVRDebug;

[assembly: AssemblyTitle("Start VR")]
[assembly: AssemblyProduct("Start VR")]

namespace StartVRApp
{
    // ------------------------------------------------------------------ setup
    static class Cfg
    {
        // What this VR setup should have (change here if the equipment changes).
        public const int ExpectedTrackers = 3;
        public const int ExpectedBaseStations = 2;
        public const double LowBattery = 0.15;

        public static string Dir;                 // install folder (= this exe's folder)
        public static string ShortcutDir = "";    // tests only
        public static string Version = "";
        public static bool Demo, Notify, AutoTest;
        public static string AutoTestDir = "";
        public static float Scale = 1f;
        public static int D(double px) { return (int)Math.Round(px * Scale); }
        public static string Ps { get { return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), @"WindowsPowerShell\v1.0\powershell.exe"); } }
        public static string ReportDir { get { return Path.Combine(Dir, "debug-reports"); } }
        public static string IssueFile { get { return Path.Combine(Dir, "live-issues.json"); } }
    }

    static class Theme
    {
        public static readonly Color Back = Color.FromArgb(243, 245, 248), Card = Color.White, Text = Color.FromArgb(31, 35, 40),
            Dim = Color.FromArgb(92, 100, 112), Green = Color.FromArgb(31, 157, 85), Amber = Color.FromArgb(214, 140, 0),
            Red = Color.FromArgb(209, 64, 58), Blue = Color.FromArgb(47, 111, 222), Gray = Color.FromArgb(150, 156, 165),
            Soft = Color.FromArgb(232, 236, 242), TryBack = Color.FromArgb(255, 246, 225), Line = Color.FromArgb(222, 226, 232),
            Dark = Color.FromArgb(22, 27, 34);
        public static Font Title = new Font("Segoe UI", 20f, FontStyle.Bold), H1 = new Font("Segoe UI", 16f, FontStyle.Bold),
            H2 = new Font("Segoe UI", 13f, FontStyle.Bold), Body = new Font("Segoe UI", 12f), Small = new Font("Segoe UI", 10f),
            BigBtn = new Font("Segoe UI", 15f, FontStyle.Bold), Btn = new Font("Segoe UI", 12f, FontStyle.Bold);
        public static Color Level(string lvl)
        {
            if (lvl == "ok") return Green; if (lvl == "warn") return Amber; if (lvl == "bad") return Red; if (lvl == "busy") return Blue; return Gray;
        }
    }

    // ------------------------------------------------------------------ program
    static class Program
    {
        [DllImport("user32.dll")] static extern bool SetProcessDPIAware();
        public static EventWaitHandle ShowSignal;

        [STAThread]
        static int Main(string[] args)
        {
            Cfg.Dir = Path.GetDirectoryName(Assembly.GetExecutingAssembly().Location);
            bool uninstall = false, quiet = false;
            string runInstall = null, logFile = null;
            for (int i = 0; i < args.Length; i++)
            {
                string a = args[i].ToLowerInvariant();
                if (a == "/uninstall") uninstall = true;
                else if (a == "/quiet") quiet = true;
                else if (a == "/notify") Cfg.Notify = true;
                else if (a == "/demo") Cfg.Demo = true;
                else if (a == "/shortcutdir" && i + 1 < args.Length) Cfg.ShortcutDir = args[++i];
                else if (a == "/runinstall" && i + 1 < args.Length) runInstall = args[++i];
                else if (a == "/log" && i + 1 < args.Length) logFile = args[++i];
                else if (a == "/autotest" && i + 1 < args.Length) { Cfg.AutoTest = true; Cfg.AutoTestDir = args[++i]; }
            }
            if (runInstall != null) return RunInstall(runInstall, logFile);
            Cfg.Version = ReadVersion();
            try { SetProcessDPIAware(); } catch { }
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            using (Graphics g = Graphics.FromHwnd(IntPtr.Zero)) Cfg.Scale = Math.Max(1f, g.DpiX / 96f);

            if (uninstall) return Uninstaller.Run(quiet);

            // one window per install folder; a second start just shows the first one
            string id = "StartVR-App-" + ((uint)Cfg.Dir.ToLowerInvariant().GetHashCode()).ToString("x8");
            bool created;
            Mutex single = new Mutex(true, @"Local\" + id, out created);
            ShowSignal = new EventWaitHandle(false, EventResetMode.AutoReset, @"Local\" + id + "-show");
            if (!created && !Cfg.AutoTest)
            {
                if (!Cfg.Notify) ShowSignal.Set();   // the watchdog's /notify: the open window sees the issue file itself
                return 0;
            }
            Application.Run(new MainForm());
            GC.KeepAlive(single);
            return 0;
        }

        // StartVR.exe (Setup) put this app in place and asks it to run the kit's installer for this folder.
        static int RunInstall(string script, string logFile)
        {
            StringBuilder log = new StringBuilder();
            int code = 1;
            try
            {
                string a = "-NoProfile -ExecutionPolicy Bypass -File \"" + script + "\" -Install -NoUpdate -InstallDir \"" + Cfg.Dir + "\"";
                if (Cfg.ShortcutDir.Length > 0) a += " -ShortcutDir \"" + Cfg.ShortcutDir + "\"";
                ProcessStartInfo psi = new ProcessStartInfo(Cfg.Ps, a);
                psi.UseShellExecute = false; psi.CreateNoWindow = true; psi.WorkingDirectory = Path.GetDirectoryName(script);
                psi.RedirectStandardOutput = true; psi.RedirectStandardError = true;
                Process p = Process.Start(psi);
                StringBuilder err = new StringBuilder();
                p.ErrorDataReceived += delegate(object s, DataReceivedEventArgs e) { if (e.Data != null) lock (err) err.AppendLine(e.Data); };
                p.BeginErrorReadLine();
                log.Append(p.StandardOutput.ReadToEnd());
                p.WaitForExit();
                lock (err) log.Append(err.ToString());
                code = p.ExitCode;
            }
            catch (Exception ex) { log.AppendLine("  [!!]    Could not run the installer: " + ex.Message); }
            if (logFile != null) { try { File.WriteAllText(logFile, log.ToString()); } catch { } }
            return code;
        }

        static string ReadVersion()
        {
            try
            {
                Match m = Regex.Match(File.ReadAllText(Path.Combine(Cfg.Dir, "Start-VR.ps1")), @"\$StartVRVersion\s*=\s*'([\d.]+)'");
                if (m.Success) return m.Groups[1].Value;
            }
            catch { }
            return "?";
        }
    }

    // ------------------------------------------------------------------ running the scripts (hidden)
    class ScriptRun
    {
        public StringBuilder Output = new StringBuilder();
        public int ExitCode = -1;

        // Runs a script from the install folder without a window. onLine/onDone are called on the UI thread.
        public static ScriptRun Start(Control ui, string script, string args, Action<string> onLine, Action<ScriptRun> onDone)
        {
            ScriptRun r = new ScriptRun();
            string a = "-NoProfile -ExecutionPolicy Bypass -File \"" + Path.Combine(Cfg.Dir, script) + "\" " + args + " -InstallDir \"" + Cfg.Dir + "\"";
            ProcessStartInfo psi = new ProcessStartInfo(Cfg.Ps, a);
            psi.UseShellExecute = false; psi.CreateNoWindow = true; psi.WorkingDirectory = Cfg.Dir;
            psi.RedirectStandardOutput = true; psi.RedirectStandardError = true;
            Thread t = new Thread(delegate()
            {
                try
                {
                    Process p = Process.Start(psi);
                    p.ErrorDataReceived += delegate(object s, DataReceivedEventArgs e) { if (e.Data != null) lock (r.Output) r.Output.AppendLine(e.Data); };
                    p.BeginErrorReadLine();
                    string line;
                    while ((line = p.StandardOutput.ReadLine()) != null)
                    {
                        lock (r.Output) r.Output.AppendLine(line);
                        string l = line;
                        if (onLine != null) Ui(ui, delegate { onLine(l); });
                    }
                    p.WaitForExit();
                    r.ExitCode = p.ExitCode;
                }
                catch (Exception ex) { lock (r.Output) r.Output.AppendLine("  [!!]    Could not run " + script + ": " + ex.Message); r.ExitCode = 1; }
                Ui(ui, delegate { if (onDone != null) onDone(r); });
            });
            t.IsBackground = true; t.Start();
            return r;
        }

        public string Text { get { lock (Output) return Output.ToString(); } }

        public static void Ui(Control c, MethodInvoker m)
        {
            try { if (c.IsHandleCreated && !c.IsDisposed) c.BeginInvoke(m); } catch { }
        }
    }

    // ------------------------------------------------------------------ problems ("issues")
    class Issue
    {
        public string Id = "", Title = "", Text = "", Fix = "", Level = "warn", Source = "";
        public bool Urgent;
        public Issue(string id, string title, string text, string fix, string level, string source)
        { Id = id; Title = title; Text = text; Fix = fix ?? ""; Level = level; Source = source; }
    }

    static class Plain
    {
        // Script output -> plain-language issues. [NEEDS FIX] lines are grouped by fix id.
        public static List<Issue> FromCheck(string output)
        {
            List<Issue> list = new List<Issue>();
            Dictionary<string, List<string>> need = new Dictionary<string, List<string>>();
            foreach (string raw in output.Split('\n'))
            {
                string l = raw.Trim();
                Match m = Regex.Match(l, @"^\[NEEDS FIX\]\s+(.*?)\s+\(fix:\s*(\w+)\)$");
                if (m.Success)
                {
                    if (!need.ContainsKey(m.Groups[2].Value)) need[m.Groups[2].Value] = new List<string>();
                    need[m.Groups[2].Value].Add(m.Groups[1].Value);
                    continue;
                }
                if (l.StartsWith("[!!]")) list.Add(Problem(l.Substring(4).Trim()));
            }
            foreach (KeyValuePair<string, List<string>> kv in need) list.Insert(0, FixIssue(kv.Key, kv.Value));
            return list;
        }

        public static Issue FixIssue(string id, List<string> lines)
        {
            string all = string.Join("\n", lines.ToArray());
            if (id == "steamvr")
            {
                List<string> why = new List<string>();
                if (all.Contains("Safe Mode")) why.Add("SteamVR is in safe mode (this happens after a crash), so add-ons like Space Calibrator are switched off.");
                if (all.Contains("Unblocked") || all.Contains("blocked")) why.Add("Some add-ons were blocked after a crash.");
                if (all.Contains("activateMultipleDrivers")) why.Add("The Index controllers are not allowed to work with this headset yet.");
                if (all.Contains("Re-enabled")) why.Add("An add-on this setup needs is switched off.");
                if (all.Contains("forcedDriver")) why.Add("SteamVR is set to use a different headset.");
                if (why.Count == 0) why.Add("Some SteamVR settings are wrong for this setup.");
                return new Issue("fix-steamvr", "SteamVR's settings need repairing", string.Join(" ", why.ToArray()), "steamvr", "bad", "check");
            }
            if (id == "calibration")
                return new Issue("fix-calibration", "Your tracking calibration was lost",
                    "Your hands and trackers won't line up with the headset. Fix puts back the last good calibration" + Between(all, "a backup from ", " can") + ".", "calibration", "bad", "check");
            if (id == "openxr")
                return new Issue("fix-openxr", "Some games may open in the wrong VR program",
                    "Fix makes SteamVR the VR program for all games. Windows will ask for permission.", "openxr", "warn", "check");
            if (id == "usb")
                return new Issue("fix-usb", "Windows power saving can switch off the headset or controllers",
                    "Fix turns off USB power saving, so the headset and wireless receivers stay connected.", "usb", "warn", "check");
            return new Issue("fix-" + id, "Something can be fixed", all, id, "warn", "check");
        }

        static string Between(string s, string a, string b)
        {
            int i = s.IndexOf(a); if (i < 0) return "";
            int j = s.IndexOf(b, i + a.Length); if (j < 0) return "";
            return " (saved " + s.Substring(i + a.Length, j - i - a.Length) + ")";
        }

        public static Issue Problem(string line)
        {
            string id = "p-" + ((uint)line.GetHashCode()).ToString("x8");
            if (line.Contains("VIVE Hub not found"))
                return new Issue(id, "VIVE Hub isn't installed", "The headset needs VIVE Hub to work with SteamVR. Install VIVE Hub, then press Start VR again.", "", "bad", "check");
            if (line.Contains("driver is not registered"))
                return new Issue(id, "Space Calibrator isn't set up", "Open Space Calibrator once while SteamVR is running, or reinstall it from Steam.", "", "bad", "check");
            if (line.Contains("Space Calibrator not found"))
                return new Issue(id, "Space Calibrator isn't installed", "Install \"OpenVR Space Calibrator\" from Steam - it lines up the controllers with the headset.", "", "bad", "check");
            if (line.Contains("SteamVR is not installed"))
                return new Issue(id, "SteamVR isn't installed", "Install SteamVR from Steam (Library > Tools > SteamVR).", "", "bad", "check");
            if (line.Contains("Steam is not installed"))
                return new Issue(id, "Steam isn't installed", "Install Steam, then SteamVR.", "", "bad", "check");
            if (line.Contains("several VIVE drivers"))
                return new Issue(id, "Old HTC software is confusing SteamVR", "Ask your helper to look at SteamVR > Settings > Startup > Manage Add-ons.", "", "bad", "check");
            if (line.Contains("SteamVR is running, so its settings"))
                return new Issue(id, "Close SteamVR first", "SteamVR's settings can only be repaired while it is closed. Close SteamVR, then press Fix again.", "", "warn", "check");
            if (line.Contains("calibration is lost and no valid backup"))
                return new Issue(id, "The calibration could not be put back", "Open Space Calibrator and calibrate again (hold the controller next to the headset and follow its steps).", "", "bad", "check");
            if (line.Contains("admin prompt declined") || line.Contains("Could not set OpenXR"))
                return new Issue(id, "Windows did not give permission", "Press Fix again and choose \"Yes\" when Windows asks.", "openxr", "warn", "check");
            if (line.Contains("could not be fixed")) return null;
            return new Issue(id, "Something needs attention", line, "", "warn", "check");
        }

        public static string FixButtonText(string fix)
        {
            if (fix == "restart") return "Fix it";
            if (fix == "apps" || fix == "vivehub") return "Start it";
            return "Fix";
        }
    }

    // ------------------------------------------------------------------ small controls
    class Stack : FlowLayoutPanel
    {
        public Stack()
        {
            FlowDirection = FlowDirection.TopDown; WrapContents = false; AutoScroll = true; BackColor = Theme.Back;
            Padding = new Padding(Cfg.D(18), Cfg.D(10), Cfg.D(18), Cfg.D(14)); DoubleBuffered = true;
        }
        protected override void OnControlAdded(ControlEventArgs e) { base.OnControlAdded(e); Fit(e.Control); }
        protected override void OnResize(EventArgs e) { base.OnResize(e); foreach (Control c in Controls) Fit(c); }
        void Fit(Control c)
        {
            int w = ClientSize.Width - Padding.Horizontal - c.Margin.Horizontal - (VerticalScroll.Visible ? 0 : SystemInformation.VerticalScrollBarWidth);
            if (w < 50) return;
            if (c is Label && ((Label)c).AutoSize) c.MaximumSize = new Size(w, 0);
            else if (c is FlowLayoutPanel && ((FlowLayoutPanel)c).AutoSize) c.MaximumSize = new Size(w, 0);
            else c.Width = w;
        }
    }

    static class Make
    {
        public static Label Text(string text, Font f, Color c)
        {
            Label l = new Label(); l.Text = text; l.Font = f; l.ForeColor = c; l.AutoSize = true; l.BackColor = Color.Transparent;
            l.Margin = new Padding(0, Cfg.D(2), 0, Cfg.D(2)); l.UseMnemonic = false;
            return l;
        }
        public static Button Button(string text, Color back, Color fore, bool big)
        {
            Button b = new Button(); b.Text = text; b.FlatStyle = FlatStyle.Flat; b.BackColor = back; b.ForeColor = fore;
            b.FlatAppearance.BorderSize = back == Theme.Card ? 1 : 0; b.FlatAppearance.BorderColor = Theme.Line;
            b.FlatAppearance.MouseOverBackColor = ControlPaint.Light(back, back == Theme.Card ? 0f : 0.15f);
            b.Font = big ? Theme.BigBtn : Theme.Btn; b.Height = Cfg.D(big ? 64 : 48); b.Cursor = Cursors.Hand; b.UseMnemonic = false;
            b.Margin = new Padding(0, Cfg.D(6), 0, Cfg.D(6));
            return b;
        }
        public static LinkLabel Link(string text, EventHandler click)
        {
            LinkLabel l = new LinkLabel(); l.Text = text; l.Font = Theme.Body; l.AutoSize = true; l.LinkColor = Theme.Blue; l.ActiveLinkColor = Theme.Blue;
            l.LinkBehavior = LinkBehavior.HoverUnderline; l.Margin = new Padding(0, Cfg.D(6), 0, Cfg.D(6)); l.BackColor = Color.Transparent;
            l.Click += click; return l;
        }
        public static GraphicsPath Round(Rectangle r, int rad)
        {
            GraphicsPath p = new GraphicsPath(); int d = rad * 2;
            p.AddArc(r.X, r.Y, d, d, 180, 90); p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
            p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90); p.AddArc(r.X, r.Bottom - d, d, d, 90, 90); p.CloseFigure();
            return p;
        }
    }

    // A white rounded card: coloured dot, title, text, optional "Try this" box, optional button. Lays itself out.
    class Card : Control
    {
        public Color DotColor = Theme.Gray;
        public bool Busy, BigTitle;
        public Label TitleL, TextL, TryL, MoreL;
        public Button Btn;
        ProgressBar bar;

        public Card(string title, string text, Color dot, bool bigTitle)
        {
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw | ControlStyles.UserPaint | ControlStyles.SupportsTransparentBackColor, true);
            BackColor = Theme.Back; DotColor = dot; BigTitle = bigTitle;
            Margin = new Padding(0, Cfg.D(6), 0, Cfg.D(6));
            TitleL = Lbl(bigTitle ? Theme.H1 : Theme.H2, Theme.Text); TextL = Lbl(Theme.Body, Theme.Dim);
            TryL = Lbl(Theme.Body, Theme.Text); TryL.BackColor = Theme.TryBack; TryL.Padding = new Padding(Cfg.D(8)); TryL.Visible = false;
            MoreL = Lbl(Theme.Small, Theme.Dim); MoreL.Visible = false;
            bar = new ProgressBar(); bar.Style = ProgressBarStyle.Marquee; bar.MarqueeAnimationSpeed = 30; bar.Visible = false; bar.Height = Cfg.D(8);
            Controls.Add(bar);
            Set(title, text, dot);
        }
        Label Lbl(Font f, Color c) { Label l = Make.Text("", f, c); l.BackColor = Theme.Card; Controls.Add(l); return l; }

        bool showText, showTry, showMore;
        public void Set(string title, string text, Color dot)
        {
            TitleL.Text = title; TextL.Text = text ?? ""; showText = !string.IsNullOrEmpty(text); TextL.Visible = showText; DotColor = dot; Relayout(); Invalidate();
        }
        public void SetTry(string t) { TryL.Text = t ?? ""; showTry = !string.IsNullOrEmpty(t); TryL.Visible = showTry; Relayout(); }
        public void SetMore(string t) { MoreL.Text = t ?? ""; showMore = !string.IsNullOrEmpty(t); MoreL.Visible = showMore; Relayout(); }
        public void SetBusy(bool b) { Busy = b; bar.Visible = b; Relayout(); Invalidate(); }
        public Button AddButton(string text, Color back, EventHandler click)
        {
            Btn = Make.Button(text, back, back == Theme.Card ? Theme.Text : Color.White, false);
            Btn.BackColor = back; Btn.Click += click; Btn.AutoSize = false;
            Size s = TextRenderer.MeasureText(text, Btn.Font); Btn.Width = s.Width + Cfg.D(36); Btn.Height = Cfg.D(44);
            Controls.Add(Btn); Relayout(); return Btn;
        }

        protected override void OnSizeChanged(EventArgs e) { base.OnSizeChanged(e); Relayout(); }

        bool laying;
        public void Relayout()
        {
            if (laying || Width < 50) return; laying = true;
            int pad = Cfg.D(16), dot = Cfg.D(BigTitle ? 22 : 16), x = pad + dot + Cfg.D(14);
            int right = Width - pad - (Btn != null ? Btn.Width + Cfg.D(12) : 0);
            int w = Math.Max(60, right - x), y = pad;
            Label[] ls = { TitleL, TextL, TryL, MoreL }; bool[] vis = { true, showText, showTry, showMore };
            for (int i = 0; i < ls.Length; i++)
            {
                if (!vis[i]) continue;
                ls[i].MaximumSize = new Size(w, 0); ls[i].Location = new Point(x, y); y += ls[i].PreferredSize.Height + Cfg.D(4);
            }
            if (Busy) { bar.Location = new Point(x, y + Cfg.D(4)); bar.Width = w; y += bar.Height + Cfg.D(10); }
            int h = Math.Max(y + pad - Cfg.D(4), pad * 2 + dot);
            if (Btn != null) { h = Math.Max(h, Btn.Height + pad * 2); Btn.Location = new Point(Width - pad - Btn.Width, (h - Btn.Height) / 2); }
            Height = h; laying = false;
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics; g.SmoothingMode = SmoothingMode.AntiAlias;
            Rectangle r = new Rectangle(0, 0, Width - 1, Height - 1);
            using (GraphicsPath p = Make.Round(r, Cfg.D(12)))
            {
                using (SolidBrush b = new SolidBrush(Theme.Card)) g.FillPath(b, p);
                using (Pen pen = new Pen(Theme.Line)) g.DrawPath(pen, p);
            }
            int pad = Cfg.D(16), dot = Cfg.D(BigTitle ? 22 : 16);
            int cy = TitleL.Top + TitleL.Height / 2 - dot / 2;
            using (SolidBrush b = new SolidBrush(DotColor)) g.FillEllipse(b, pad, cy, dot, dot);
        }
    }

    // A pill with a coloured dot: "Left hand  good"
    class Chip : Control
    {
        public string Name1 = "", Mood = ""; public Color DotColor = Theme.Gray;
        public Chip(string name, string mood, Color c)
        {
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.SupportsTransparentBackColor, true);
            BackColor = Theme.Back; Margin = new Padding(0, Cfg.D(3), Cfg.D(8), Cfg.D(3)); Update1(name, mood, c);
        }
        public void Update1(string name, string mood, Color c)
        {
            if (name == Name1 && mood == Mood && c == DotColor) return;
            Name1 = name; Mood = mood; DotColor = c;
            Size a = TextRenderer.MeasureText(name, Theme.Body), b = TextRenderer.MeasureText(mood, Theme.H2);
            Size = new Size(Cfg.D(34) + a.Width + b.Width, Math.Max(a.Height, b.Height) + Cfg.D(12));
            Invalidate();
        }
        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics; g.SmoothingMode = SmoothingMode.AntiAlias;
            using (GraphicsPath p = Make.Round(new Rectangle(0, 0, Width - 1, Height - 1), Height / 2 - 1))
            { using (SolidBrush b = new SolidBrush(Theme.Card)) g.FillPath(b, p); using (Pen pen = new Pen(Theme.Line)) g.DrawPath(pen, p); }
            int d = Cfg.D(12);
            using (SolidBrush b = new SolidBrush(DotColor)) g.FillEllipse(b, Cfg.D(10), (Height - d) / 2, d, d);
            Size a = TextRenderer.MeasureText(Name1, Theme.Body);
            TextRenderer.DrawText(g, Name1, Theme.Body, new Point(Cfg.D(28), (Height - a.Height) / 2), Theme.Text);
            Size b2 = TextRenderer.MeasureText(Mood, Theme.H2);
            TextRenderer.DrawText(g, Mood, Theme.H2, new Point(Cfg.D(28) + a.Width, (Height - b2.Height) / 2), DotColor == Theme.Green ? Theme.Green : DotColor);
        }
    }

    // ------------------------------------------------------------------ tracking snapshot (copied under the probe's lock)
    class DevSnap
    {
        public int Index, Class; public string Name = "", Role = "", Status = "", Serial = ""; public bool Lighthouse;
        public double X, Z; public double Battery = -1; public bool Charging; public double LostSeconds;
    }
    class Snap
    {
        public double Now; public List<DevSnap> Devices = new List<DevSnap>();
        public List<double[]> Events = new List<double[]>();     // t, device, causeIndex
        public List<string> EventCause = new List<string>();
        public List<string[]> Diagnosis = new List<string[]>();
        public int TestCount; public TestRun LastTest; public string ActiveTest = ""; public double TestEnd;

        public static Snap Take(Analyzer a)
        {
            Snap s = new Snap(); s.Now = a.Now;
            foreach (DeviceState d in a.Devices.Values)
            {
                DevSnap x = new DevSnap(); x.Index = d.Info.Index; x.Class = d.Info.Class; x.Name = d.Info.Name; x.Role = d.Info.Role;
                x.Status = d.Status; x.Serial = d.Info.Serial; x.Lighthouse = d.Info.IsLighthouse; x.X = d.P[0]; x.Z = d.P[2];
                x.Battery = d.Info.Battery; x.Charging = d.Info.Charging; x.LostSeconds = d.LostSeconds;
                s.Devices.Add(x);
            }
            s.Devices.Sort(delegate(DevSnap p, DevSnap q) { return p.Index.CompareTo(q.Index); });
            for (int i = Math.Max(0, a.Events.Count - 300); i < a.Events.Count; i++)
            { s.Events.Add(new double[] { a.Events[i].T, a.Events[i].Device }); s.EventCause.Add(a.Events[i].Cause ?? ""); }
            s.Diagnosis = a.Diagnosis();
            s.TestCount = a.TestRuns.Count; if (s.TestCount > 0) s.LastTest = a.TestRuns[s.TestCount - 1];
            s.ActiveTest = a.ActiveTest; s.TestEnd = a.TestEnd;
            return s;
        }
    }

    static class Track
    {
        // Same plain texts as the browser page ({d} = device)
        public static readonly Dictionary<string, string[]> Friendly = new Dictionary<string, string[]>
        {
            { "headset",     new[] { "The headset is losing its place", "When this happens everything around you jumps, so your hands look like they fly off.", "Turn on more lights, close the curtains if sun shines in, cover mirrors, and gently wipe the cameras on the front of the headset." } },
            { "calibration", new[] { "Your hands and body drift away from the headset", "The headset and the base stations are no longer lined up.", "Redo the calibration in Space Calibrator. For a permanent fix, ask your helper about putting a tracker on the headset." } },
            { "basedrift",   new[] { "Your hands and body drift away from the headset", "The headset and the base stations are slowly sliding apart.", "Redo the calibration in Space Calibrator, and check the base stations are fixed firmly." } },
            { "playspace",   new[] { "The whole room moved", "Everything moved at once - something is moving the play area.", "Check OVR Advanced Settings: a button may be set to move or turn the play area." } },
            { "optical",     new[] { "{d} jumps around", "Only this one is affected, so it is something in the room, not the computer.", "Cover mirrors, windows, shiny furniture and TV screens near where it happens." } },
            { "noise",       new[] { "{d} is a bit shaky", "It wobbles even when it is not moving.", "Cover shiny surfaces nearby and make sure the base stations can see it clearly." } },
            { "radio",       new[] { "{d} keeps cutting out", "It stops for a moment and then carries on - this is the wireless signal.", "Move its little USB receiver closer to where you play, on a USB extension cable." } },
            { "battery",     new[] { "{d} needs charging", "", "Plug it in to charge." } },
            { "all_lost",    new[] { "The base stations lost everything for a moment", "Everything they track dropped out at the same time.", "Check both base stations are switched on, are not blocked, and are not in direct sunlight." } },
            { "occlusion",   new[] { "Short drop-outs now and then", "This is normal when your body blocks the base stations for a moment.", "" } },
        };

        public static string Nice(DevSnap d)
        {
            if (d.Class == 1) return "Headset";
            if (d.Class == 2) return d.Role == "left" ? "Left hand" : d.Role == "right" ? "Right hand" : "Controller";
            if (d.Class == 3) { Match m = Regex.Match(d.Name, @"^Tracker (.*?)\s*\("); return m.Success && m.Groups[1].Value.Length > 0 ? "Tracker (" + m.Groups[1].Value + ")" : d.Name; }
            return d.Name;
        }
        public static string NiceDevice(string name) { return (name ?? "").Replace("Left controller", "Left hand").Replace("Right controller", "Right hand"); }

        // [level, word]: ok good / warn jumpy / warn charge me / bad lost / bad cutting out / dim off
        public static string[] Mood(DevSnap d, Snap s)
        {
            if (d.Status == "disconnected") return new[] { "dim", "off" };
            if (d.Status == "frozen") return new[] { "bad", "cutting out" };
            if (d.Status != "ok") return new[] { "bad", "lost" };
            for (int i = s.Events.Count - 1; i >= 0; i--)
            {
                if (s.Now - s.Events[i][0] > 15) break;
                string c = s.EventCause[i];
                if ((int)s.Events[i][1] == d.Index && (c == "optical" || c == "radio" || c == "other_tracking" || (d.Class == 1 && c == "headset"))) return new[] { "warn", "jumpy" };
            }
            if (d.Battery >= 0 && d.Battery < Cfg.LowBattery && !d.Charging) return new[] { "warn", "charge me" };
            return new[] { "ok", "good" };
        }
        public static Color MoodColor(string lvl) { return lvl == "ok" ? Theme.Green : lvl == "warn" ? Theme.Amber : lvl == "bad" ? Theme.Red : Theme.Gray; }
    }

    // Top-down picture of the player (base stations left out), labels placed so they don't overlap.
    class TopView : Control
    {
        public Snap S;
        double cx, cz, span = 3;
        public TopView()
        {
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw | ControlStyles.UserPaint, true);
            Height = Cfg.D(280); Margin = new Padding(0, Cfg.D(6), 0, Cfg.D(6));
        }
        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics; g.SmoothingMode = SmoothingMode.AntiAlias;
            using (GraphicsPath p = Make.Round(new Rectangle(0, 0, Width - 1, Height - 1), Cfg.D(12)))
            using (SolidBrush b = new SolidBrush(Theme.Dark)) g.FillPath(b, p);
            if (S == null) return;
            List<DevSnap> list = new List<DevSnap>();
            double minx = 1e9, maxx = -1e9, minz = 1e9, maxz = -1e9;
            foreach (DevSnap d in S.Devices)
            {
                if (d.Status == "disconnected" || d.Class == 4) continue;
                list.Add(d); minx = Math.Min(minx, d.X); maxx = Math.Max(maxx, d.X); minz = Math.Min(minz, d.Z); maxz = Math.Max(maxz, d.Z);
            }
            if (list.Count > 0)
            {
                double sp = Math.Max(Math.Max(maxx - minx, maxz - minz), 1.4) + 0.8;
                cx += ((minx + maxx) / 2 - cx) * 0.08; cz += ((minz + maxz) / 2 - cz) * 0.08; span += (sp - span) * 0.08;
            }
            double sc = Math.Min(Width, Height) / span;
            double ox = Width / 2.0 - cx * sc, oy = Height / 2.0 - cz * sc;
            using (Pen grid = new Pen(Color.FromArgb(40, 48, 58)))
                for (int i = -20; i <= 20; i++)
                {
                    float x = (float)(ox + i * sc), y = (float)(oy + i * sc);
                    if (x > 0 && x < Width) g.DrawLine(grid, x, 2, x, Height - 3);
                    if (y > 0 && y < Height) g.DrawLine(grid, 2, y, Width - 3, y);
                }
            if (list.Count == 0)
            {
                TextRenderer.DrawText(g, "Waiting for your devices...", Theme.Body, new Rectangle(0, 0, Width, Height), Color.FromArgb(160, 170, 180),
                    TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter);
                return;
            }
            list.Sort(delegate(DevSnap a, DevSnap b) { return Rank(a).CompareTo(Rank(b)); });
            List<Rectangle> taken = new List<Rectangle>();
            List<Point> pts = new List<Point>();
            foreach (DevSnap d in list)
            {
                string[] m = Track.Mood(d, S);
                int r = Cfg.D(d.Class == 1 ? 11 : 9);
                Point q = new Point((int)(ox + d.X * sc), (int)(oy + d.Z * sc));
                using (SolidBrush b = new SolidBrush(Track.MoodColor(m[0]))) g.FillEllipse(b, q.X - r, q.Y - r, 2 * r, 2 * r);
                taken.Add(new Rectangle(q.X - r, q.Y - r, 2 * r, 2 * r)); pts.Add(q);
            }
            for (int k = 0; k < list.Count; k++)
            {
                string name = Track.Nice(list[k]); Size ts = TextRenderer.MeasureText(name, Theme.Body);
                int r = Cfg.D(list[k].Class == 1 ? 11 : 9); Point q = pts[k];
                Rectangle[] c = {
                    new Rectangle(q.X + r + Cfg.D(5), q.Y - ts.Height / 2, ts.Width, ts.Height),
                    new Rectangle(q.X - r - Cfg.D(5) - ts.Width, q.Y - ts.Height / 2, ts.Width, ts.Height),
                    new Rectangle(q.X - ts.Width / 2, q.Y - r - ts.Height - Cfg.D(2), ts.Width, ts.Height),
                    new Rectangle(q.X - ts.Width / 2, q.Y + r + Cfg.D(2), ts.Width, ts.Height) };
                foreach (Rectangle b in c)
                {
                    if (b.Left < 2 || b.Right > Width - 2 || b.Top < 2 || b.Bottom > Height - 2) continue;
                    bool free = true; foreach (Rectangle o in taken) if (o.IntersectsWith(b)) { free = false; break; }
                    if (!free) continue;
                    taken.Add(b); TextRenderer.DrawText(g, name, Theme.Body, b.Location, Color.FromArgb(214, 220, 228)); break;
                }
            }
        }
        static int Rank(DevSnap d) { return d.Class == 1 ? 0 : d.Class == 2 ? 1 : 2; }
    }

    // ------------------------------------------------------------------ main window
    class MainForm : Form
    {
        Panel host;
        Label headerSub;
        NotifyIcon tray;
        System.Windows.Forms.Timer tick;
        bool vrRunning, busy;
        DateTime vrSince = DateTime.MinValue;
        string page = "home";

        // problems shown on Home (check results + live)
        List<Issue> checkIssues = new List<Issue>();
        Dictionary<string, Issue> liveIssues = new Dictionary<string, Issue>();
        HashSet<string> notified = new HashSet<string>();
        bool checkedBeforeStart;
        string busyTitle = "", busyText = "";
        string lastResultTitle = "", lastResultText = ""; Color lastResultColor = Theme.Gray;

        // the shared live tracking reader (runs while VR runs)
        public Probe Live; bool liveStarting; DateTime liveRetry = DateTime.MinValue;
        Probe demo;
        Dictionary<string, DateTime> devProblemSince = new Dictionary<string, DateTime>();
        HashSet<string> seenDevices = new HashSet<string>();

        public MainForm()
        {
            Text = "Start VR"; BackColor = Theme.Back; Font = Theme.Body;
            ClientSize = new Size(Cfg.D(600), Cfg.D(800)); MinimumSize = new Size(Cfg.D(480), Cfg.D(560));
            StartPosition = FormStartPosition.CenterScreen;
            try { Icon = Icon.ExtractAssociatedIcon(Assembly.GetExecutingAssembly().Location); } catch { }

            Panel header = new Panel(); header.Dock = DockStyle.Top; header.Height = Cfg.D(78); header.BackColor = Theme.Card;
            Label t = Make.Text("Start VR", Theme.Title, Theme.Text); t.Location = new Point(Cfg.D(18), Cfg.D(10)); header.Controls.Add(t);
            headerSub = Make.Text("VIVE Focus Vision + Index controllers + trackers", Theme.Small, Theme.Dim);
            headerSub.Location = new Point(Cfg.D(21), Cfg.D(48)); header.Controls.Add(headerSub);
            header.Paint += delegate(object s, PaintEventArgs e) { using (Pen p = new Pen(Theme.Line)) e.Graphics.DrawLine(p, 0, header.Height - 1, header.Width, header.Height - 1); };
            host = new Panel(); host.Dock = DockStyle.Fill; host.BackColor = Theme.Back;
            Controls.Add(host); Controls.Add(header);

            tray = new NotifyIcon(); tray.Icon = Icon ?? SystemIcons.Application; tray.Text = "Start VR"; tray.Visible = true;
            tray.Click += delegate { BringBack(); }; tray.BalloonTipClicked += delegate { BringBack(); };

            tick = new System.Windows.Forms.Timer(); tick.Interval = 2000; tick.Tick += delegate { Tick2s(); };
            if (Cfg.Notify) { WindowState = FormWindowState.Minimized; ShowInTaskbar = true; }
            ShowHome();
        }

        protected override bool ShowWithoutActivation { get { return Cfg.Notify; } }

        protected override void OnShown(EventArgs e)
        {
            base.OnShown(e);
            Thread w = new Thread(delegate() { while (true) { Program.ShowSignal.WaitOne(); ScriptRun.Ui(this, BringBack); } });
            w.IsBackground = true; w.Start();
            tick.Start(); Tick2s();
            if (Cfg.AutoTest) new AutoTest(this).Run();
        }

        protected override void OnFormClosing(FormClosingEventArgs e)
        {
            if (Live != null) { try { Live.Stop(); } catch { } }
            if (demo != null) { try { demo.Stop(); } catch { } }
            tray.Visible = false;
            base.OnFormClosing(e);
        }

        public void BringBack()
        {
            if (WindowState == FormWindowState.Minimized) WindowState = FormWindowState.Normal;
            Show(); Activate();
        }

        // ---------------------------------------------------------- periodic: VR state, live issues, device monitor
        void Tick2s()
        {
            bool now = Process.GetProcessesByName("vrserver").Length > 0;
            if (now && !vrRunning) vrSince = DateTime.Now;
            if (!now && vrRunning) { StopLive(); devProblemSince.Clear(); seenDevices.Clear(); RemoveLive("dev-"); }
            bool changed = now != vrRunning; vrRunning = now;
            ReadIssueFile();
            if (vrRunning) { EnsureLive(); CheckDevices(); }
            if (changed && page == "home" && !busy) ShowHome();
        }

        void ReadIssueFile()
        {
            Dictionary<string, Issue> found = new Dictionary<string, Issue>();
            try
            {
                if (File.Exists(Cfg.IssueFile))
                {
                    string json = File.ReadAllText(Cfg.IssueFile, Encoding.UTF8);
                    foreach (Match m in Regex.Matches(json, @"\{[^{}]*\}"))
                    {
                        string id = JStr(m.Value, "id"); if (id.Length == 0) continue;
                        Issue i = new Issue("w-" + id, JStr(m.Value, "title"), JStr(m.Value, "text"), JStr(m.Value, "fix"), "bad", "watchdog");
                        i.Urgent = Regex.IsMatch(m.Value, "\"urgent\"\\s*:\\s*true");
                        found[i.Id] = i;
                    }
                }
            }
            catch { return; }
            bool changed = false;
            foreach (string k in new List<string>(liveIssues.Keys))
                if (k.StartsWith("w-") && !found.ContainsKey(k)) { liveIssues.Remove(k); changed = true; }
            foreach (Issue i in found.Values)
                if (!liveIssues.ContainsKey(i.Id)) { liveIssues[i.Id] = i; changed = true; Announce(i); }
            if (changed && page == "home" && !busy) ShowHome();
        }

        static string JStr(string obj, string key)
        {
            Match m = Regex.Match(obj, "\"" + key + "\"\\s*:\\s*\"((?:[^\"\\\\]|\\\\.)*)\"");
            if (!m.Success) return "";
            return Regex.Unescape(m.Groups[1].Value);
        }

        // Tell the player without interrupting the game: notification + flashing taskbar. A crash may come to the front.
        void Announce(Issue i)
        {
            if (notified.Contains(i.Id)) return;
            notified.Add(i.Id);
            try { tray.ShowBalloonTip(8000, "Start VR: " + i.Title, i.Text, ToolTipIcon.Warning); } catch { }
            if (i.Urgent && !Cfg.AutoTest) { BringBack(); return; }
            Flash();
        }

        [StructLayout(LayoutKind.Sequential)] struct FLASHWINFO { public uint cbSize; public IntPtr hwnd; public uint dwFlags; public uint uCount; public uint dwTimeout; }
        [DllImport("user32.dll")] static extern bool FlashWindowEx(ref FLASHWINFO f);
        void Flash()
        {
            try { FLASHWINFO f = new FLASHWINFO(); f.cbSize = (uint)Marshal.SizeOf(f); f.hwnd = Handle; f.dwFlags = 2 | 12; f.uCount = 5; FlashWindowEx(ref f); } catch { }
        }

        void RemoveLive(string prefix)
        {
            bool ch = false;
            foreach (string k in new List<string>(liveIssues.Keys)) if (k.StartsWith(prefix)) { liveIssues.Remove(k); notified.Remove(k); ch = true; }
            if (ch && page == "home" && !busy) ShowHome();
        }

        // ---------------------------------------------------------- the live tracking reader
        void EnsureLive()
        {
            if (Live != null || liveStarting || DateTime.Now < liveRetry) return;
            if ((DateTime.Now - vrSince).TotalSeconds < 15) return;     // let SteamVR finish starting
            string dll = FindOpenVRDll();
            if (dll == null) { liveRetry = DateTime.Now.AddMinutes(1); return; }
            liveStarting = true;
            Thread t = new Thread(delegate()
            {
                Probe p = new Probe(); string err;
                try { err = p.Start("live", dll, Path.Combine(Cfg.Dir, @"debug\debug-view.html"), 48765, "{}", Cfg.ReportDir); }
                catch (Exception ex) { err = ex.Message; }
                ScriptRun.Ui(this, delegate
                {
                    liveStarting = false;
                    if (err.Length > 0 || !vrRunning) { try { p.Stop(); } catch { } liveRetry = DateTime.Now.AddSeconds(30); return; }
                    Live = p;
                });
            });
            t.IsBackground = true; t.Start();
        }
        void StopLive() { if (Live != null) { Probe p = Live; Live = null; ThreadPool.QueueUserWorkItem(delegate { try { p.Stop(); } catch { } }); } }

        string openvrDll;
        public string FindOpenVRDll()
        {
            if (openvrDll != null && File.Exists(openvrDll)) return openvrDll;
            try
            {
                foreach (Process p in Process.GetProcessesByName("vrserver"))
                {
                    string exe = p.MainModule.FileName;                     // ...\SteamVR\bin\win64\vrserver.exe
                    string dll = Path.Combine(Path.GetDirectoryName(exe), "openvr_api.dll");
                    if (File.Exists(dll)) { openvrDll = dll; return dll; }
                }
            }
            catch { }
            if (steamVRDir != null)
            {
                string dll = Path.Combine(steamVRDir, @"bin\win64\openvr_api.dll");
                if (File.Exists(dll)) { openvrDll = dll; return dll; }
            }
            return null;
        }
        public string steamVRDir;

        // Equipment problems during play: missing / lost / low battery / serious tracking findings.
        void CheckDevices()
        {
            if (Live == null || (DateTime.Now - vrSince).TotalSeconds < 45) return;
            Snap s;
            try { s = Live.Read<Snap>(Snap.Take); } catch { return; }
            Dictionary<string, Issue> want = new Dictionary<string, Issue>();
            foreach (DevSnap d in s.Devices)
            {
                if (d.Class == 4) continue;
                string key = d.Serial.Length > 0 ? d.Serial : d.Index.ToString();
                string n = Track.Nice(d);
                if (d.Status == "ok") { seenDevices.Add(key); devProblemSince.Remove(key); }
                else if (!devProblemSince.ContainsKey(key)) devProblemSince[key] = DateTime.Now;
                double bad = devProblemSince.ContainsKey(key) ? (DateTime.Now - devProblemSince[key]).TotalSeconds : 0;
                if (d.Status == "disconnected" && seenDevices.Contains(key) && bad > 10)
                    want["dev-off-" + key] = new Issue("dev-off-" + key, n + " switched off", "Switch it back on. If it keeps switching off, charge it.", "", "warn", "monitor");
                else if (d.Status != "ok" && d.Status != "disconnected" && bad > 8)
                    want["dev-lost-" + key] = new Issue("dev-lost-" + key, n + " can't be seen", d.Class == 1
                        ? "The headset has lost its place. Check the room is well lit and the cameras on the front are clean."
                        : "The base stations can't see it. Check nothing is covering it or the base stations.", "", "warn", "monitor");
                if (d.Battery >= 0 && d.Battery < Cfg.LowBattery && !d.Charging && d.Status != "disconnected")
                    want["dev-bat-" + key] = new Issue("dev-bat-" + key, n + " battery is low (" + (int)(d.Battery * 100) + "%)", "Charge it soon, or it will switch off.", "", "warn", "monitor");
            }
            foreach (string[] f in s.Diagnosis)
            {
                if (f[1] != "high") continue;
                string[] fr; if (!Track.Friendly.TryGetValue(f[3], out fr)) continue;
                string dev = Track.NiceDevice(f[4]);
                want["dev-trk-" + f[3] + dev] = new Issue("dev-trk-" + f[3] + dev, fr[0].Replace("{d}", dev.Length > 0 ? dev : "One device"),
                    (fr[1].Length > 0 ? fr[1] + " " : "") + (fr[2].Length > 0 ? "Try this: " + fr[2] : ""), "", "warn", "monitor");
            }
            bool ch = false;
            foreach (string k in new List<string>(liveIssues.Keys))
                if (k.StartsWith("dev-") && !want.ContainsKey(k)) { liveIssues.Remove(k); ch = true; }
            foreach (Issue i in want.Values)
                if (!liveIssues.ContainsKey(i.Id)) { liveIssues[i.Id] = i; ch = true; Announce(i); }
            if (ch && page == "home" && !busy) ShowHome();
        }

        // ---------------------------------------------------------- pages
        Stack NewPage(string name)
        {
            page = name;
            foreach (Control c in host.Controls) c.Dispose();
            host.Controls.Clear();
            Stack st = new Stack(); st.Dock = DockStyle.Fill; host.Controls.Add(st);
            return st;
        }

        public Card StatusCard;
        public List<Card> IssueCards = new List<Card>();

        public void ShowHome()
        {
            Stack st = NewPage("home");
            st.SuspendLayout();
            IssueCards.Clear();

            List<Issue> issues = new List<Issue>(checkIssues);
            issues.AddRange(liveIssues.Values);
            int fixable = 0; foreach (Issue i in issues) if (i.Fix.Length > 0) fixable++;

            // status
            string title, text; Color c;
            if (busy) { title = busyTitle; text = busyText; c = Theme.Blue; }
            else if (lastResultTitle.Length > 0 && !vrRunning) { title = lastResultTitle; text = lastResultText; c = lastResultColor; }
            else if (vrRunning && issues.Count > 0) { title = "VR is running"; text = issues.Count == 1 ? "1 thing needs your attention (below)." : issues.Count + " things need your attention (below)."; c = Theme.Amber; }
            else if (vrRunning) { title = "VR is running"; text = "Have fun! If anything goes wrong, it will show up here."; c = Theme.Green; }
            else if (issues.Count > 0) { title = "Some things need fixing"; text = fixable > 0 ? "Press Fix on each one, or Fix all. Nothing is changed until you press a button." : "Have a look at the message below."; c = Theme.Amber; }
            else { title = "VR is off"; text = "Switch on the base stations, the headset and the controllers, then press Start VR."; c = Theme.Gray; }
            StatusCard = new Card(title, text, c, true); StatusCard.SetBusy(busy);
            st.Controls.Add(StatusCard);

            foreach (Issue i in issues) st.Controls.Add(IssueCard(i));
            if (fixable >= 2 && !busy)
            {
                Button all = Make.Button(checkedBeforeStart && !vrRunning ? "Fix all and start VR" : "Fix all", Theme.Green, Color.White, false);
                all.Click += delegate { FixAll(issues); }; st.Controls.Add(all);
            }

            // main buttons
            Button start;
            if (checkedBeforeStart && !vrRunning && issues.Count > 0 && !busy)
            {
                start = Make.Button(fixable > 0 ? "Start VR without fixing" : "Start VR anyway", Theme.Card, Theme.Text, false);
                start.Click += delegate { RunStart(new List<string>()); };
            }
            else
            {
                start = Make.Button(vrRunning ? "VR is running" : "Start VR", Theme.Green, Color.White, true);
                start.Enabled = !vrRunning && !busy;
                if (!start.Enabled) start.BackColor = Color.FromArgb(160, 205, 178);
                start.Click += delegate { CheckThenStart(); };
            }
            st.Controls.Add(start);
            Button wrong = Make.Button("Something's wrong?", Theme.Blue, Color.White, true);
            wrong.Enabled = !busy; wrong.Click += delegate { ShowTrouble(); }; st.Controls.Add(wrong);
            Button restart = Make.Button("Restart VR", Theme.Card, Theme.Text, false);
            restart.Enabled = !busy; restart.Click += delegate { RunRestart(new List<string>()); }; st.Controls.Add(restart);

            Label help = Make.Text("Restart VR closes SteamVR and the VR apps and starts them again. VIVE Hub is never closed.", Theme.Small, Theme.Dim);
            st.Controls.Add(help);
            st.Controls.Add(Make.Link("For helpers...", delegate(object s, EventArgs e) { HelperMenu((Control)s); }));
            st.ResumeLayout();
        }

        Card IssueCard(Issue i)
        {
            Card c = new Card(i.Title, i.Text, Theme.Level(i.Level), false);
            if (i.Fix.Length > 0 && !busy) { Issue ii = i; c.AddButton(Plain.FixButtonText(i.Fix), Theme.Green, delegate { FixOne(ii); }); }
            IssueCards.Add(c);
            return c;
        }

        void SetBusy(string title, string text)
        {
            busy = title.Length > 0; busyTitle = title; busyText = text;
            if (busy) lastResultTitle = "";
            if (page == "home") ShowHome();
        }
        void SetResult(string title, string text, Color c) { lastResultTitle = title; lastResultText = text; lastResultColor = c; }

        // ---------------------------------------------------------- actions (each runs a script hidden)
        string ShortcutArg { get { return Cfg.ShortcutDir.Length > 0 ? " -ShortcutDir \"" + Cfg.ShortcutDir + "\"" : ""; } }

        public void CheckThenStart()
        {
            ShowHomeIfNeeded();
            SetBusy("Checking your setup...", "This takes a few seconds.");
            ScriptRun.Start(this, "Start-VR.ps1", "-CheckOnly", null, delegate(ScriptRun r)
            {
                checkIssues = Plain.FromCheck(r.Text); checkIssues.RemoveAll(delegate(Issue x) { return x == null; });
                checkedBeforeStart = true;
                if (checkIssues.Count == 0) { RunStart(new List<string>()); return; }
                SetBusy("", "");
            });
        }

        void RunStart(List<string> fixes)
        {
            ShowHomeIfNeeded();
            string fx = fixes.Count > 0 ? string.Join(",", fixes.ToArray()) : "none";
            checkIssues.Clear(); checkedBeforeStart = false;
            SetBusy("Starting VR...", "This takes about a minute. Put the headset on when the SteamVR window appears.");
            ScriptRun.Start(this, "Start-VR.ps1", "-Fix " + fx, delegate(string line) { Progress(line); }, delegate(ScriptRun r) { AfterRun(r, "VR is starting", "Put the headset on. Problems will show up here."); });
        }

        void RunRestart(List<string> fixes)
        {
            ShowHomeIfNeeded();
            string fx = fixes.Count > 0 ? string.Join(",", fixes.ToArray()) : "none";
            checkIssues.Clear(); checkedBeforeStart = false;
            foreach (string k in new List<string>(liveIssues.Keys)) if (k.StartsWith("w-")) liveIssues.Remove(k);
            SetBusy("Restarting VR...", "Closing SteamVR and the VR apps, then starting them again. This takes about a minute.");
            ScriptRun.Start(this, "Start-VR.ps1", "-Restart -Fix " + fx, delegate(string line) { Progress(line); }, delegate(ScriptRun r) { AfterRun(r, "VR is starting again", "Put the headset on. Problems will show up here."); });
        }

        void Progress(string line)
        {
            string t = null;
            if (line.Contains("Starting VIVE Hub")) t = "Starting VIVE Hub and waiting for the headset...";
            else if (line.Contains("Launching SteamVR")) t = "Starting SteamVR...";
            else if (line.Contains("Closing SteamVR")) t = "Closing SteamVR and the VR apps...";
            else if (line.Contains("was updated")) t = "Start VR was updated - starting the new version...";
            else if (line.Contains("[FIXED]")) t = "Fixing: " + line.Substring(line.IndexOf("[FIXED]") + 7).Trim();
            if (t != null && busy) { busyText = t; if (page == "home" && StatusCard != null) StatusCard.Set(busyTitle, t, Theme.Blue); }
        }

        void AfterRun(ScriptRun r, string okTitle, string okText)
        {
            List<Issue> probs = Plain.FromCheck(r.Text); probs.RemoveAll(delegate(Issue x) { return x == null || x.Fix.Length > 0; });
            checkIssues = probs;
            SetResult(okTitle, okText, Theme.Green);
            if (r.Text.Contains("was updated")) SetResult(okTitle, okText + " (Start VR was updated.)", Theme.Green);
            SetBusy("", "");
        }

        void FixOne(Issue i) { List<Issue> one = new List<Issue>(); one.Add(i); FixAll(one); }

        void FixAll(List<Issue> issues)
        {
            List<string> ids = new List<string>(); bool restart = false;
            foreach (Issue i in issues)
            {
                if (i.Fix.Length == 0) continue;
                if (i.Fix == "restart") restart = true;
                else if (!ids.Contains(i.Fix)) ids.Add(i.Fix);
            }
            if (restart) { if (!ids.Contains("steamvr")) ids.Add("steamvr"); if (!ids.Contains("calibration")) ids.Add("calibration"); RunRestart(ids); return; }
            if (ids.Count == 0) return;
            bool beforeStart = checkedBeforeStart && !vrRunning && issues.Count > 1 && issues.Count == checkIssues.Count + CountLive();
            if (beforeStart) { RunStart(ids); return; }     // "Fix all and start VR"
            SetBusy("Fixing...", "One moment.");
            ScriptRun.Start(this, "Start-VR.ps1", "-FixOnly -Fix " + string.Join(",", ids.ToArray()), delegate(string line) { Progress(line); }, delegate(ScriptRun r)
            {
                foreach (Issue i in issues) { if (i.Fix.Length > 0) { liveIssues.Remove(i.Id); checkIssues.Remove(i); } }
                List<Issue> probs = Plain.FromCheck(r.Text); probs.RemoveAll(delegate(Issue x) { return x == null || x.Fix.Length > 0; });
                foreach (Issue p in probs) checkIssues.Add(p);
                bool wasBefore = checkedBeforeStart;
                if (checkedBeforeStart && checkIssues.Count == 0) checkedBeforeStart = false;
                SetResult(probs.Count == 0 ? "Fixed" : "Not everything could be fixed", probs.Count == 0 ? (wasBefore && !vrRunning ? "Press Start VR when you're ready." : "All done.") : "Have a look below.", probs.Count == 0 ? Theme.Green : Theme.Amber);
                SetBusy("", "");
            });
        }
        int CountLive() { return liveIssues.Count; }

        void ShowHomeIfNeeded() { if (page != "home") ShowHome(); }

        // ---------------------------------------------------------- troubleshooter
        public bool TroubleDone;
        public void ShowTrouble()
        {
            TroubleDone = false;
            Stack st = NewPage("trouble");
            st.Controls.Add(BackLink());
            st.Controls.Add(Make.Text("Let's find out what's wrong", Theme.H1, Theme.Text));
            Card wait = new Card("Checking everything...", "The headset, the controllers, the trackers, the base stations and the programs. This takes a few seconds.", Theme.Blue, false);
            wait.SetBusy(true); st.Controls.Add(wait);

            string prep = Path.Combine(Path.GetTempPath(), "startvr-prep-" + Process.GetCurrentProcess().Id + ".txt");
            int pending = 2; string check = ""; string[] prepLines = new string[0];
            Action done = delegate
            {
                if (--pending > 0 || page != "trouble") return;
                try { if (File.Exists(prep)) { prepLines = File.ReadAllLines(prep); File.Delete(prep); } } catch { }
                if (prepLines.Length > 0 && prepLines[0].Trim().Length > 0) steamVRDir = prepLines[0].Trim();
                RenderTrouble(check, prepLines.Length > 1 ? prepLines[1] : "");
            };
            ScriptRun.Start(this, "Debug-VR.ps1", "-Prepare \"" + prep + "\"", null, delegate(ScriptRun r) { done(); });
            ScriptRun.Start(this, "Start-VR.ps1", "-CheckOnly", null, delegate(ScriptRun r) { check = r.Text; done(); });
        }

        Control BackLink()
        {
            LinkLabel b = Make.Link("< Back", delegate { if (page == "tracking") FinishTracking(true); else ShowHome(); });
            b.Font = Theme.H2; return b;
        }

        void RenderTrouble(string checkOutput, string softwareJson)
        {
            Stack st = NewPage("trouble");
            st.SuspendLayout();
            st.Controls.Add(BackLink());
            st.Controls.Add(Make.Text("Let's find out what's wrong", Theme.H1, Theme.Text));
            List<Card> rows = new List<Card>();
            int problems = 0;

            // 1) equipment (needs SteamVR running)
            Label h1 = Make.Text("Your equipment", Theme.H2, Theme.Dim); h1.Margin = new Padding(0, Cfg.D(10), 0, 0); st.Controls.Add(h1);
            if (!vrRunning || Live == null)
            {
                Card c = new Card(vrRunning ? "Still connecting to SteamVR..." : "VR is not running",
                    vrRunning ? "Wait a few seconds and press Check again." : "Press Start VR first, so I can check the headset, controllers and trackers.", Theme.Gray, false);
                if (!vrRunning) c.AddButton("Start VR", Theme.Green, delegate { CheckThenStart(); });
                st.Controls.Add(c);
            }
            else
            {
                Snap s = Live.Read<Snap>(Snap.Take);
                foreach (Card c in EquipmentCards(s, ref problems)) st.Controls.Add(c);
            }

            // 2) settings that can be fixed + things that need attention
            List<Issue> fixes = Plain.FromCheck(checkOutput); fixes.RemoveAll(delegate(Issue x) { return x == null; });
            foreach (Issue i in liveIssues.Values) if (i.Source == "watchdog") fixes.Add(i);
            Label h2 = Make.Text("Programs and settings", Theme.H2, Theme.Dim); h2.Margin = new Padding(0, Cfg.D(14), 0, 0); st.Controls.Add(h2);
            foreach (Issue i in fixes)
            {
                problems++;
                Card c = new Card(i.Title, i.Text, Theme.Level(i.Level), false);
                if (i.Fix.Length > 0) { Issue ii = i; c.AddButton(Plain.FixButtonText(i.Fix), Theme.Green, delegate { FixOne(ii); ShowHome(); }); }
                st.Controls.Add(c);
            }
            foreach (Card c in SoftwareCards(softwareJson, ref problems)) st.Controls.Add(c);

            // summary at the top
            Card sum = new Card(problems == 0 ? "Everything looks fine" : (problems == 1 ? "Found 1 thing" : "Found " + problems + " things"),
                problems == 0 ? (vrRunning ? "If tracking still looks wrong, use Watch my tracking below while you play." : "Start VR, then check again if something isn't right.")
                              : "Look at the red and orange ones below - each says what to do.", problems == 0 ? Theme.Green : Theme.Amber, true);
            st.Controls.Add(sum); st.Controls.SetChildIndex(sum, 2);     // under "< Back" and the title

            Button watch = Make.Button("Watch my tracking live", Theme.Blue, Color.White, true);
            watch.Click += delegate { ShowTracking(false); }; st.Controls.Add(watch);
            Button again = Make.Button("Check again", Theme.Card, Theme.Text, false);
            again.Click += delegate { ShowTrouble(); }; st.Controls.Add(again);
            st.ResumeLayout();
            TroubleDone = true;
        }

        List<Card> EquipmentCards(Snap s, ref int problems)
        {
            List<Card> list = new List<Card>();
            DevSnap head = null, left = null, right = null; List<DevSnap> trackers = new List<DevSnap>(); int bases = 0;
            foreach (DevSnap d in s.Devices)
            {
                if (d.Status == "disconnected") continue;
                if (d.Class == 1) head = d; else if (d.Class == 2 && d.Role == "left") left = d; else if (d.Class == 2 && d.Role == "right") right = d;
                else if (d.Class == 3) trackers.Add(d); else if (d.Class == 4) bases++;
            }
            if (head == null) { problems++; list.Add(new Card("SteamVR can't see the headset", "Check the headset is switched on, its cable is plugged into the graphics card, and VIVE Hub shows it as connected.", Theme.Red, false)); }
            else if (head.Status != "ok") { problems++; list.Add(new Card("The headset can't track", "Turn on more lights, close the curtains if the sun shines in, and gently wipe the cameras on the front of the headset.", Theme.Red, false)); }
            else list.Add(new Card("Headset is on and tracking", null, Theme.Green, false));
            for (int k = 0; k < 2; k++)
            {
                DevSnap d = k == 0 ? left : right; string name = k == 0 ? "Left hand" : "Right hand";
                if (d == null) { problems++; list.Add(new Card(name + " controller is off", "Switch it on: hold the System button (below the trackpad) until it beeps. If it won't switch on, charge it.", Theme.Red, false)); }
                else if (d.Status != "ok") { problems++; list.Add(new Card(name + " can't be seen", "The base stations can't see it. Check nothing is covering it or the base stations.", Theme.Amber, false)); }
                else list.Add(new Card(name + " is on and tracking", Bat(d), Theme.Green, false));
            }
            int okTr = 0; foreach (DevSnap t in trackers) if (t.Status == "ok") okTr++;
            if (trackers.Count < Cfg.ExpectedTrackers) { problems++; list.Add(new Card("Only " + trackers.Count + " of " + Cfg.ExpectedTrackers + " trackers are on", "Switch on the missing tracker: hold its button until the light turns green. Charge it if it won't switch on.", Theme.Amber, false)); }
            else if (okTr < trackers.Count) { problems++; list.Add(new Card((trackers.Count - okTr) + " tracker(s) can't be seen", "Check nothing is covering them or the base stations.", Theme.Amber, false)); }
            else list.Add(new Card("All " + trackers.Count + " trackers are on and tracking", null, Theme.Green, false));
            if (bases == 0) { problems++; list.Add(new Card("No base stations found", "Check both base stations are plugged in and their light is on (green).", Theme.Red, false)); }
            else if (bases < Cfg.ExpectedBaseStations) { problems++; list.Add(new Card("Only " + bases + " base station found", "Check the other one is plugged in, its light is on, and nothing blocks it.", Theme.Amber, false)); }
            else list.Add(new Card(bases + " base stations are working", null, Theme.Green, false));
            foreach (DevSnap d in s.Devices)
                if (d.Battery >= 0 && d.Battery < Cfg.LowBattery && !d.Charging && d.Status != "disconnected")
                { problems++; list.Add(new Card(Track.Nice(d) + " battery is low (" + (int)(d.Battery * 100) + "%)", "Charge it soon, or it will switch off.", Theme.Amber, false)); }
            foreach (string[] f in s.Diagnosis)
            {
                if (f[1] == "low") continue;
                string[] fr; if (!Track.Friendly.TryGetValue(f[3], out fr)) continue;
                string dev = Track.NiceDevice(f[4]);
                problems++;
                Card c = new Card(fr[0].Replace("{d}", dev.Length > 0 ? dev : "One device"), fr[1], f[1] == "high" ? Theme.Red : Theme.Amber, false);
                if (fr[2].Length > 0) c.SetTry("Try this: " + fr[2]);
                list.Add(c);
            }
            return list;
        }
        static string Bat(DevSnap d) { return d.Battery >= 0 ? "Battery " + (int)(d.Battery * 100) + "%" + (d.Charging ? " (charging)" : "") : null; }

        List<Card> SoftwareCards(string json, ref int problems)
        {
            List<Card> list = new List<Card>();
            foreach (Match m in Regex.Matches(json ?? "", @"\{[^{}]*\}"))
            {
                string name = JStr(m.Value, "name"), lvl = JStr(m.Value, "level"), status = JStr(m.Value, "status"), note = JStr(m.Value, "note");
                if (name.Length == 0) continue;
                // shown elsewhere (fixable settings) or only for helpers
                if (name == "SteamVR safe mode" || name == "Blocked drivers" || name == "Disabled drivers" || name == "Multiple drivers" ||
                    name == "Driver settings found" || name == "USB selective suspend" || name == "steamvr.vrsettings") continue;
                string title = name + ": " + status, text = null; Color c = Theme.Level(lvl); string fix = "";
                bool running = status.StartsWith("running");
                if (name == "SteamVR") { title = running ? "SteamVR is running" : "SteamVR is not running"; c = running ? Theme.Green : Theme.Gray; }
                else if (name == "VIVE Hub")
                {
                    if (status == "not installed") { title = "VIVE Hub isn't installed"; text = "The headset needs VIVE Hub to work with SteamVR."; c = Theme.Red; }
                    else if (running) { title = "VIVE Hub is running"; c = Theme.Green; }
                    else if (vrRunning) { title = "VIVE Hub isn't running"; text = "The headset needs it to track."; c = Theme.Red; fix = "vivehub"; }
                    else { title = "VIVE Hub is ready"; text = "It starts when you press Start VR."; c = Theme.Green; }
                }
                else if (name == "Space Calibrator")
                {
                    if (status == "not installed") { title = "Space Calibrator isn't installed"; text = "Install \"OpenVR Space Calibrator\" from Steam."; c = Theme.Red; }
                    else if (running) { title = "Space Calibrator is running"; c = Theme.Green; }
                    else if (vrRunning) { title = "Space Calibrator isn't running"; text = "Your hands and trackers can drift away from the headset without it."; c = Theme.Red; fix = "apps"; }
                    else { title = "Space Calibrator is ready"; text = "It starts with VR."; c = Theme.Green; }
                }
                else if (name == "Space Calibrator driver")
                {
                    if (lvl == "ok") continue;
                    title = "Space Calibrator isn't set up in SteamVR"; text = "Open Space Calibrator once while SteamVR is running, or reinstall it from Steam."; c = Theme.Red;
                }
                else if (name == "Calibration")
                {
                    if (lvl == "ok") { title = "Calibration is saved"; c = Theme.Green; }
                    else if (lvl == "warn") { title = "Calibration is saved"; text = "Tip for your helper: turn on \"auto-start continuous calibration\" in Space Calibrator so drift is corrected while you play."; c = Theme.Amber; }
                    else { title = "No calibration saved yet"; text = "Open Space Calibrator and calibrate once. Start VR keeps a copy from then on."; c = Theme.Red; }
                }
                else if (name == "VRCFaceTracking")
                {
                    if (status == "not installed") continue;
                    if (running) { title = "Face tracking is running"; c = Theme.Green; }
                    else if (vrRunning) { title = "Face tracking isn't running"; text = "Your avatar's face won't move."; c = Theme.Amber; fix = "apps"; }
                    else { title = "Face tracking is ready"; text = "It starts with VR."; c = Theme.Green; }
                }
                else if (name == "OVR Advanced Settings" || name == "OVR Toolkit")
                {
                    if (status == "not installed") continue;
                    title = name + (running ? " is running" : " is installed"); c = Theme.Green;
                }
                else if (name == "Lighthouse wireless dongles")
                {
                    title = "Wireless receivers: " + status;
                    if (lvl != "ok") text = "There should be one for each controller and tracker. Put them on USB extension cables where you play, spread apart.";
                }
                else if (note.Length > 0 && lvl != "ok") text = note;
                if (c == Theme.Red || c == Theme.Amber) problems++;
                Card card = new Card(title, text, c, false);
                if (fix.Length > 0) { string f2 = fix; card.AddButton(Plain.FixButtonText(fix), Theme.Green, delegate { FixOne(new Issue("sw-" + f2, title, "", f2, "bad", "trouble")); ShowHome(); }); }
                list.Add(card);
            }
            return list;
        }

        // ---------------------------------------------------------- tracking check (live view inside the app)
        Probe tracking; bool trackingDemo;
        Card tStatus; FlowLayoutPanel tChips; TopView tView; Label tToast; Panel tButtons; Card tWizard; FlowLayoutPanel tWizBtns;
        System.Windows.Forms.Timer tTimer; DateTime toastUntil;
        Dictionary<int, Chip> chips = new Dictionary<int, Chip>();
        public static int WizardReady = 10, WizardSeconds = 30;   // the autotest shortens these

        public void ShowTracking(bool demoMode)
        {
            StopTrackingTimer();
            trackingDemo = demoMode;
            Stack st = NewPage("tracking");
            st.Controls.Add(BackLink());
            st.Controls.Add(Make.Text(demoMode ? "Tracking check (demo)" : "Tracking check", Theme.H1, Theme.Text));
            if (demoMode) st.Controls.Add(Make.Text("DEMO - these are pretend devices with pretend problems.", Theme.Body, Theme.Amber));

            if (demoMode)
            {
                if (demo == null)
                {
                    demo = new Probe();
                    string err = demo.Start("simulate", "", Path.Combine(Cfg.Dir, @"debug\debug-view.html"), 48790, "{}", Cfg.ReportDir);
                    if (err.Length > 0) { demo = null; st.Controls.Add(new Card("The demo could not start", err, Theme.Red, false)); return; }
                }
                tracking = demo;
            }
            else
            {
                if (!vrRunning)
                {
                    Card c = new Card("VR is not running", "Press Start VR first (headset and controllers on), then open the tracking check again.", Theme.Gray, true);
                    c.AddButton("Start VR", Theme.Green, delegate { CheckThenStart(); }); st.Controls.Add(c); return;
                }
                if (Live == null)
                {
                    Card c = new Card("Connecting to SteamVR...", "This takes a few seconds after SteamVR starts.", Theme.Blue, true); c.SetBusy(true); st.Controls.Add(c);
                    vrSince = DateTime.Now.AddSeconds(-60); liveRetry = DateTime.MinValue; EnsureLive();
                    System.Windows.Forms.Timer w = new System.Windows.Forms.Timer(); w.Interval = 1000;
                    int tries = 0;
                    w.Tick += delegate { tries++; if (page != "tracking") { w.Stop(); return; } if (Live != null) { w.Stop(); ShowTracking(false); } else if (tries > 30) { w.Stop(); c.SetBusy(false); c.Set("Could not connect to SteamVR", "Try Restart VR, then open the tracking check again.", Theme.Red); } };
                    w.Start(); return;
                }
                tracking = Live;
            }

            tStatus = new Card("Starting...", "", Theme.Gray, true); st.Controls.Add(tStatus);
            tChips = new FlowLayoutPanel(); tChips.AutoSize = true; tChips.AutoSizeMode = AutoSizeMode.GrowAndShrink; tChips.WrapContents = true;
            tChips.BackColor = Theme.Back; tChips.Margin = new Padding(0, Cfg.D(4), 0, Cfg.D(4)); chips.Clear(); st.Controls.Add(tChips);
            tToast = Make.Text("", Theme.Body, Theme.Blue); tToast.Visible = false; st.Controls.Add(tToast);
            tWizard = new Card("", "", Theme.Blue, true); tWizard.Visible = false; st.Controls.Add(tWizard);
            tWizBtns = new FlowLayoutPanel(); tWizBtns.AutoSize = true; tWizBtns.AutoSizeMode = AutoSizeMode.GrowAndShrink; tWizBtns.BackColor = Theme.Back;
            tWizBtns.Visible = false; st.Controls.Add(tWizBtns);

            // buttons first, then the panel: its layout must run with the buttons in it
            tButtons = new Panel(); tButtons.BackColor = Theme.Back;
            Button glitch = Make.Button("It just glitched!", Theme.Amber, Color.White, true);
            glitch.Click += delegate { Glitch(); };
            Button refl = Make.Button("Check for reflections", Theme.Card, Theme.Text, false);
            refl.Click += delegate { WizardIntro(); };
            Button fin = Make.Button("Finish", Theme.Card, Theme.Text, false);
            fin.Click += delegate { FinishTracking(false); };
            Button[] tb = new[] { glitch, refl, fin };
            foreach (Button b in tb) tButtons.Controls.Add(b);
            EventHandler lay = delegate
            {
                int w = tButtons.Width, y = 0;
                foreach (Button b in tb) { b.Width = w; b.Location = new Point(0, y); y += b.Height + Cfg.D(8); }
                if (tButtons.Height != y) tButtons.Height = y;
            };
            tButtons.Resize += lay;
            st.Controls.Add(tButtons);
            lay(null, EventArgs.Empty);
            st.Controls.Add(Make.Text("Press \"It just glitched!\" the moment something looks wrong in VR, so it can be matched to what the tracking did.", Theme.Small, Theme.Dim));
            tView = new TopView(); st.Controls.Add(tView);
            st.Controls.Add(Make.Text("Seen from above: the dots are you. Green = fine, orange = jumpy, red = lost.", Theme.Small, Theme.Dim));
            st.Controls.Add(Make.Link("Show all details (for helpers)", delegate { try { Process.Start("http://127.0.0.1:" + tracking.Port + "/"); } catch { } }));
            KeyPreview = true;

            tTimer = new System.Windows.Forms.Timer(); tTimer.Interval = 150; tTimer.Tick += delegate { RenderTracking(); }; tTimer.Start();
            RenderTracking();
        }

        void StopTrackingTimer() { if (tTimer != null) { tTimer.Stop(); tTimer.Dispose(); tTimer = null; } }

        protected override bool ProcessCmdKey(ref Message msg, Keys keyData)
        {
            if (page == "tracking" && keyData == Keys.M && tracking != null) { Glitch(); return true; }
            return base.ProcessCmdKey(ref msg, keyData);
        }

        public Snap LastSnap;
        void RenderTracking()
        {
            if (page != "tracking" || tracking == null) { StopTrackingTimer(); return; }
            if (!trackingDemo && tracking != Live) { StopTrackingTimer(); ShowTracking(false); return; }   // SteamVR went away
            Snap s; try { s = tracking.Read<Snap>(Snap.Take); } catch { return; }
            LastSnap = s;
            // chips: base stations only when something is wrong with them
            HashSet<int> keep = new HashSet<int>();
            foreach (DevSnap d in s.Devices)
            {
                string[] m = Track.Mood(d, s);
                if (d.Class == 4 && m[0] != "bad") continue;
                keep.Add(d.Index);
                Chip c;
                if (!chips.TryGetValue(d.Index, out c)) { c = new Chip(Track.Nice(d), m[1], Track.MoodColor(m[0])); chips[d.Index] = c; tChips.Controls.Add(c); }
                else c.Update1(Track.Nice(d), m[1], Track.MoodColor(m[0]));
            }
            foreach (int k in new List<int>(chips.Keys)) if (!keep.Contains(k)) { tChips.Controls.Remove(chips[k]); chips[k].Dispose(); chips.Remove(k); }

            // status: the most important finding in plain words
            List<string[]> serious = new List<string[]>(); foreach (string[] f in s.Diagnosis) if (f[1] != "low") serious.Add(f);
            string title, text, tryThis = "", more = ""; Color col;
            if (s.Devices.Count == 0) { title = "Waiting for your devices..."; text = "Make sure the headset and controllers are switched on."; col = Theme.Gray; }
            else if (serious.Count == 0)
            {
                title = "Tracking looks good"; col = Theme.Green;
                text = tracking.Uptime < 60 ? "Nothing has gone wrong so far. Keep playing normally - this keeps watching." : "Nothing has gone wrong. Keep playing normally - this keeps watching.";
            }
            else
            {
                string[] f = serious[0]; string[] fr;
                if (!Track.Friendly.TryGetValue(f[3], out fr)) fr = new[] { f[2], "", f[6] };
                string dev = Track.NiceDevice(f[4]);
                title = fr[0].Replace("{d}", dev.Length > 0 ? dev : "One device"); text = fr[1]; col = f[1] == "high" ? Theme.Red : Theme.Amber;
                if (fr[2].Length > 0) tryThis = "Try this: " + fr[2];
                if (serious.Count > 1) more = "Also found " + (serious.Count - 1) + " other thing" + (serious.Count > 2 ? "s" : "") + " - fix this one first.";
            }
            if (tStatus.TitleL.Text != title || tStatus.TextL.Text != text) tStatus.Set(title, text, col);
            if (tStatus.TryL.Text != tryThis) tStatus.SetTry(tryThis);
            if (tStatus.MoreL.Text != more) tStatus.SetMore(more);
            if (tToast.Visible && DateTime.Now > toastUntil) tToast.Visible = false;
            tView.S = s; tView.Invalidate();
            WizardTick(s);
        }

        void Glitch()
        {
            tracking.Command("mark", "");
            tToast.Text = "Thanks - noted. If nothing shows up, the game probably stuttered; the tracking itself was fine.";
            tToast.Visible = true; toastUntil = DateTime.Now.AddSeconds(6);
        }

        // reflections check: step by step
        string wPhase = ""; int wLeft; DateTime wNext; int wTests;
        public void WizardIntro()
        {
            wPhase = "intro";
            tWizard.Visible = true; tWizBtns.Visible = true; tButtons.Visible = false;
            tWizard.Set("Check for reflections", "1. Put both controllers and the trackers down where you normally play (on the floor or a chair).\n2. Take the headset off and put it down too.\n3. Press Start, then step away and don't touch anything for " + WizardSeconds + " seconds.", Theme.Blue);
            WizardButtons("Start", delegate { WizardStart(); }, "Cancel");
        }
        void WizardButtons(string a, EventHandler onA, string b)
        {
            while (tWizBtns.Controls.Count > 0) { Control c = tWizBtns.Controls[0]; tWizBtns.Controls.RemoveAt(0); c.Dispose(); }
            if (a != null)
            {
                Button x = Make.Button(a, Theme.Green, Color.White, false); x.Width = Cfg.D(200); x.Margin = new Padding(0, Cfg.D(4), Cfg.D(10), Cfg.D(4));
                x.Click += onA; tWizBtns.Controls.Add(x);
            }
            if (b != null)
            {
                Button y = Make.Button(b, Theme.Card, Theme.Text, false); y.Width = Cfg.D(160); y.Margin = new Padding(0, Cfg.D(4), 0, Cfg.D(4));
                y.Click += delegate { if (wPhase == "run") tracking.Command("stoptest", ""); WizardClose(); }; tWizBtns.Controls.Add(y);
            }
        }
        void WizardClose() { wPhase = ""; tWizard.Visible = false; tWizBtns.Visible = false; tButtons.Visible = true; }
        public void WizardStart()
        {
            wPhase = "ready"; wLeft = WizardReady; wNext = DateTime.Now.AddSeconds(1);
            wTests = tracking.Read<int>(delegate(Analyzer a) { return a.TestRuns.Count; });
            tWizard.Set("Step away now", "Starting in " + wLeft + "... Don't touch anything.", Theme.Blue);
            WizardButtons(null, null, "Cancel");
        }
        void WizardTick(Snap s)
        {
            if (wPhase != "ready" && wPhase != "run" && wPhase != "wait") return;
            if (DateTime.Now < wNext) return;
            wNext = DateTime.Now.AddSeconds(1); wLeft--;
            if (wPhase == "ready")
            {
                if (wLeft > 0) { tWizard.Set("Step away now", "Starting in " + wLeft + "... Don't touch anything.", Theme.Blue); return; }
                wPhase = "run"; wLeft = WizardSeconds; tracking.Command("test", "still:" + WizardSeconds);
                tWizard.Set("Checking... keep everything still", WizardSeconds + " seconds left.", Theme.Blue);
            }
            else if (wPhase == "run")
            {
                if (wLeft > 0) { tWizard.Set("Checking... keep everything still", wLeft + " seconds left.", Theme.Blue); return; }
                wPhase = "wait"; wLeft = 4;
            }
            else if (wPhase == "wait")
            {
                if (s.TestCount > wTests && s.LastTest != null) { WizardResult(s); return; }
                if (wLeft <= 0) { wPhase = "done"; tWizard.Set("The check did not finish", "Please try again.", Theme.Amber); WizardButtons("OK", delegate { WizardClose(); }, null); }
            }
        }
        public string WizardOutcome = "";
        void WizardResult(Snap s)
        {
            wPhase = "done";
            List<string> moved = new List<string>(), bad = new List<string>(); int checkedN = 0;
            TestRun t = s.LastTest;
            for (int i = 0; i < t.Index.Count; i++)
            {
                DevSnap dev = null; foreach (DevSnap d in s.Devices) if (d.Index == t.Index[i]) dev = d;
                if (dev == null || !dev.Lighthouse) continue;      // reflections only affect base-station-tracked devices
                checkedN++;
                string v = t.Verdict[i];
                if (v.Contains("MOVED")) moved.Add(Track.Nice(dev));
                else if (Regex.IsMatch(v, "jump|loss|freeze|noisy|spike")) bad.Add(Track.Nice(dev));
            }
            string title, text; Color c;
            if (bad.Count >= 3 && bad.Count == checkedN - moved.Count)
            { title = "Everything shifted at the same time"; text = "That is not reflections - the headset and the base stations are losing their alignment. Follow the tip at the top."; c = Theme.Amber; }
            else if (bad.Count > 0)
            { title = string.Join(", ", bad.ToArray()) + " moved by itself"; text = "Nothing was touching it, so this usually means reflections: cover mirrors, windows, shiny surfaces and TV screens near it, then try again."; c = Theme.Amber; }
            else { title = "Everything stayed perfectly still"; text = "No reflection problems where the devices are now."; c = Theme.Green; }
            if (moved.Count > 0) text += " (" + string.Join(", ", moved.ToArray()) + " got moved during the check, so it could not be checked.)";
            WizardOutcome = title;
            tWizard.Set(title, text, c);
            WizardButtons("OK", delegate { WizardClose(); }, null);
        }

        public string LastReportTxt = "";
        public void FinishTracking(bool goHome)
        {
            StopTrackingTimer();
            Probe p = tracking; tracking = null;
            if (p == null) { ShowHome(); return; }
            string json = "";
            try { json = p.SaveReport(); } catch { }
            if (p == demo) { try { demo.Stop(); } catch { } demo = null; }
            Stack st = NewPage("done");
            if (json.Length == 0) { ShowHome(); return; }
            Card c = new Card("Saving the results...", "", Theme.Blue, true); c.SetBusy(true); st.Controls.Add(c);
            ScriptRun.Start(this, "Debug-VR.ps1", "-SummarizeReport \"" + json + "\"", null, delegate(ScriptRun r)
            {
                LastReportTxt = Path.ChangeExtension(json, ".txt");
                if (goHome) { ShowHome(); return; }
                c.SetBusy(false);
                c.Set("All done", "The results were saved. If you are getting help, send the newest file from the results folder to your helper.", Theme.Green);
                Button open = Make.Button("Open the results folder", Theme.Card, Theme.Text, false);
                open.Click += delegate { OpenFolder(Cfg.ReportDir, LastReportTxt); }; st.Controls.Add(open);
                Button home = Make.Button("Back to start", Theme.Blue, Color.White, true);
                home.Click += delegate { ShowHome(); }; st.Controls.Add(home);
            });
        }

        static void OpenFolder(string dir, string select)
        {
            try
            {
                if (select != null && File.Exists(select)) Process.Start("explorer.exe", "/select,\"" + select + "\"");
                else { Directory.CreateDirectory(dir); Process.Start("explorer.exe", "\"" + dir + "\""); }
            }
            catch { }
        }

        // ---------------------------------------------------------- helpers' menu
        void HelperMenu(Control anchor)
        {
            ContextMenuStrip m = new ContextMenuStrip(); m.Font = Theme.Body;
            m.Items.Add("Full setup check (technical)", null, delegate { TechCheck(); });
            m.Items.Add("Tracking check (live)", null, delegate { ShowTracking(false); });
            m.Items.Add("Tracking check demo (pretend devices)", null, delegate { ShowTracking(true); });
            ToolStripItem det = m.Items.Add("Tracking details in the browser", null, delegate { if (Live != null) try { Process.Start("http://127.0.0.1:" + Live.Port + "/"); } catch { } });
            det.Enabled = Live != null;
            m.Items.Add("Check for updates", null, delegate { CheckUpdates(); });
            m.Items.Add(new ToolStripSeparator());
            m.Items.Add("Open tracking reports folder", null, delegate { OpenFolder(Cfg.ReportDir, null); });
            m.Items.Add("Open logs folder", null, delegate { OpenFolder(Path.Combine(Cfg.Dir, "logs"), null); });
            m.Items.Add("Uninstall Start VR...", null, delegate { if (Uninstaller.Run(false) == 0) { tray.Visible = false; Environment.Exit(0); } });
            m.Items.Add(new ToolStripSeparator());
            ToolStripItem v = m.Items.Add("Start VR v" + Cfg.Version); v.Enabled = false;
            m.Show(anchor, new Point(0, anchor.Height));
        }

        void TechCheck()
        {
            SetBusy("Checking (technical)...", "One moment.");
            ScriptRun.Start(this, "Start-VR.ps1", "-CheckOnly", null, delegate(ScriptRun r) { SetBusy("", ""); TextWindow("Setup check (technical)", r.Text); });
        }

        void CheckUpdates()
        {
            if (vrRunning) { MessageBox.Show(this, "Close SteamVR first, then check for updates.", "Start VR", MessageBoxButtons.OK, MessageBoxIcon.Information); return; }
            SetBusy("Looking for updates...", "One moment.");
            ScriptRun.Start(this, "Update-StartVR.ps1", "", null, delegate(ScriptRun r)
            {
                SetBusy("", "");
                if (r.ExitCode == 10)
                {
                    MessageBox.Show(this, "Start VR was updated. It will now open again.", "Start VR", MessageBoxButtons.OK, MessageBoxIcon.Information);
                    try { Process.Start(Path.Combine(Cfg.Dir, "Start VR.exe")); } catch { }
                    tray.Visible = false; Environment.Exit(0);
                }
                else if (r.ExitCode == 0) MessageBox.Show(this, "You have the latest version (v" + Cfg.Version + ").", "Start VR", MessageBoxButtons.OK, MessageBoxIcon.Information);
                else TextWindow("Update", r.Text);
            });
        }

        void TextWindow(string title, string text)
        {
            Form f = new Form(); f.Text = title; f.ClientSize = new Size(Cfg.D(760), Cfg.D(560)); f.StartPosition = FormStartPosition.CenterParent;
            TextBox tb = new TextBox(); tb.Multiline = true; tb.ReadOnly = true; tb.ScrollBars = ScrollBars.Both; tb.WordWrap = false;
            tb.Font = new Font("Consolas", 10f); tb.Dock = DockStyle.Fill; tb.Text = text.Replace("\r\n", "\n").Replace("\n", "\r\n"); tb.BackColor = Color.White;
            f.Controls.Add(tb); f.Show(this);
        }
    }

    // ------------------------------------------------------------------ uninstall (Settings > Apps)
    static class Uninstaller
    {
        public static int Run(bool quiet)
        {
            if (!quiet && MessageBox.Show("Remove Start VR from this PC?\n\nYour calibration backups, tracking reports and logs are kept, and SteamVR's settings are left as they are.",
                    "Uninstall Start VR", MessageBoxButtons.YesNo, MessageBoxIcon.Question) != DialogResult.Yes) return 1;
            // A running .exe can't be removed, so this app hands over to the uninstall script and
            // exits: the script waits for it to close (-WaitForPid), removes everything incl. this
            // file, and shows the result (-ShowDone).
            string sc = Cfg.ShortcutDir.Length > 0 ? " -ShortcutDir \"" + Cfg.ShortcutDir + "\"" : "";
            string a = "-NoProfile -ExecutionPolicy Bypass -File \"" + Path.Combine(Cfg.Dir, "Start-VR.ps1") + "\" -Uninstall -InstallDir \"" + Cfg.Dir + "\"" + sc +
                       " -WaitForPid " + Process.GetCurrentProcess().Id + (quiet ? "" : " -ShowDone");
            ProcessStartInfo psi = new ProcessStartInfo(Cfg.Ps, a);
            psi.UseShellExecute = false; psi.CreateNoWindow = true; psi.WorkingDirectory = Path.GetTempPath();
            try { Process.Start(psi); return 0; }
            catch (Exception ex)
            {
                if (!quiet) MessageBox.Show("Start VR could not be removed: " + ex.Message, "Uninstall Start VR", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return 1;
            }
        }
    }

    // ------------------------------------------------------------------ self-test (tests\Test-StartVR.ps1)
    class AutoTest
    {
        MainForm f; List<string> results = new List<string>(); int step; DateTime wait; System.Windows.Forms.Timer t;
        public AutoTest(MainForm form) { f = form; }
        public void Run()
        {
            MainForm.WizardReady = 1; MainForm.WizardSeconds = 6;
            Directory.CreateDirectory(Cfg.AutoTestDir);
            t = new System.Windows.Forms.Timer(); t.Interval = 250; t.Tick += delegate { try { Step(); } catch (Exception ex) { Add("error", ex.ToString().Replace("\r", " ").Replace("\n", " ")); Done(); } }; t.Start();
            wait = DateTime.Now.AddSeconds(1);
        }
        void Add(string k, string v) { results.Add(k + "=" + v); }
        void Shot(string name)
        {
            try { using (Bitmap b = new Bitmap(f.Width, f.Height)) { f.DrawToBitmap(b, new Rectangle(0, 0, f.Width, f.Height)); b.Save(Path.Combine(Cfg.AutoTestDir, name + ".png")); } }
            catch (Exception ex) { Add("shot-" + name, ex.Message); }
        }
        void Step()
        {
            if (DateTime.Now < wait) return;
            switch (step)
            {
                case 0: Shot("1-home"); Add("home_status", f.StatusCard.TitleL.Text); f.ShowTrouble(); step++; wait = DateTime.Now.AddSeconds(1); break;
                case 1: if (!f.TroubleDone) return; Shot("2-trouble"); Add("trouble", "done"); f.ShowTracking(true); step++; wait = DateTime.Now.AddSeconds(6); break;
                case 2:
                    Shot("3-tracking"); Add("devices", f.LastSnap != null ? f.LastSnap.Devices.Count.ToString() : "0");
                    f.WizardIntro(); step++; wait = DateTime.Now.AddSeconds(1); break;
                case 3: Shot("4-wizard-intro"); f.WizardStart(); step++; wait = DateTime.Now.AddSeconds(12); break;
                case 4: Shot("5-wizard-result"); Add("wizard", f.WizardOutcome); f.FinishTracking(false); step++; wait = DateTime.Now.AddSeconds(2); break;
                case 5:
                    if (f.LastReportTxt.Length == 0 || !File.Exists(f.LastReportTxt)) { if ((DateTime.Now - wait).TotalSeconds > 60) { Add("report", "missing"); step++; } return; }
                    Shot("6-done"); Add("report", f.LastReportTxt);
                    File.WriteAllText(Cfg.IssueFile, "[{\"id\":\"crash\",\"title\":\"SteamVR crashed\",\"text\":\"Press Fix to start again.\",\"fix\":\"restart\",\"urgent\":true,\"time\":\"12:00\"}]");
                    f.ShowHome(); step++; wait = DateTime.Now.AddSeconds(5); break;
                case 6: Shot("7-home-issue"); Add("issue_cards", f.IssueCards.Count.ToString()); if (f.IssueCards.Count > 0) Add("issue_title", f.IssueCards[0].TitleL.Text);
                    try { File.Delete(Cfg.IssueFile); } catch { }
                    Done(); break;
            }
        }

        void Done()
        {
            t.Stop();
            Add("finished", "yes");
            File.WriteAllLines(Path.Combine(Cfg.AutoTestDir, "results.txt"), results.ToArray());
            Environment.Exit(0);
        }
    }
}
