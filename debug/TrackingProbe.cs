// TrackingProbe.cs - live tracking diagnostics for Start VR's "Debug VR" mode.
//
// Compiled at runtime by Debug-VR.ps1 (Add-Type, C# 5 / .NET Framework 4.x).
// KEEP THIS FILE C# 5 COMPATIBLE: no $"" strings, no ?. operator, no nameof,
// no expression-bodied members, no out var, no tuples. Pure ASCII.
//
// READ-ONLY: talks to SteamVR as a "Background" OpenVR app (never starts
// SteamVR, never changes anything). Only these IVRSystem functions are
// called: GetDeviceToAbsoluteTrackingPose, GetTrackedDeviceActivityLevel,
// GetControllerRoleForTrackedDeviceIndex, GetTrackedDeviceClass,
// IsTrackedDeviceConnected, Get{Bool,Float,Int32,String}TrackedDeviceProperty.
//
// Interface layout from Valve's openvr.h (SteamVR 2.18.4, IVRSystem_026).
// Function-table slots are 0-based positions in class IVRSystem.

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

namespace StartVRDebug
{
    // ------------------------------------------------------------------ native
    public static class Native
    {
        [DllImport("kernel32", SetLastError = true, CharSet = CharSet.Unicode)]
        public static extern IntPtr LoadLibrary(string path);

        [DllImport("winmm.dll")] public static extern uint timeBeginPeriod(uint ms);
        [DllImport("winmm.dll")] public static extern uint timeEndPeriod(uint ms);

        [DllImport("openvr_api", CallingConvention = CallingConvention.Cdecl)]
        public static extern uint VR_InitInternal2(ref int peError, int eApplicationType, IntPtr pStartupInfo);

        [DllImport("openvr_api", CallingConvention = CallingConvention.Cdecl)]
        public static extern void VR_ShutdownInternal();

        [DllImport("openvr_api", CallingConvention = CallingConvention.Cdecl)]
        public static extern IntPtr VR_GetGenericInterface([MarshalAs(UnmanagedType.LPStr)] string pchInterfaceVersion, ref int peError);
    }

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    public delegate void D_GetPoses(int eOrigin, float fPredictedSeconds, IntPtr pPoses, uint unCount);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    public delegate int D_IdxToInt(uint unDeviceIndex);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    [return: MarshalAs(UnmanagedType.I1)]
    public delegate bool D_IdxToBool(uint unDeviceIndex);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    [return: MarshalAs(UnmanagedType.I1)]
    public delegate bool D_BoolProp(uint unDeviceIndex, int prop, ref int pError);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    public delegate float D_FloatProp(uint unDeviceIndex, int prop, ref int pError);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    public delegate int D_IntProp(uint unDeviceIndex, int prop, ref int pError);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    public delegate uint D_StringProp(uint unDeviceIndex, int prop, IntPtr pchValue, uint unBufferSize, ref int pError);

    public class OpenVRSystem : IDisposable
    {
        public const string InterfaceVersion = "IVRSystem_026";
        // 0-based slots in class IVRSystem (openvr.h, IVRSystem_026)
        const int SlotGetPoses = 12, SlotActivity = 16, SlotRoleForIndex = 19, SlotClass = 20,
                  SlotConnected = 21, SlotBool = 22, SlotFloat = 23, SlotInt32 = 24, SlotString = 28;
        public const int MaxDevices = 64;
        public const int PoseSize = 80;   // TrackedDevicePose_t, pack 8

        public const int Prop_TrackingSystemName = 1000, Prop_ModelNumber = 1001, Prop_SerialNumber = 1002,
            Prop_ManufacturerName = 1005, Prop_DeviceIsWireless = 1010, Prop_DeviceIsCharging = 1011,
            Prop_DeviceBatteryPercentage = 1012, Prop_DeviceProvidesBatteryStatus = 1026,
            Prop_ControllerType = 7000, Prop_ConnectedWirelessDongle = 1009;

        D_GetPoses getPoses; D_IdxToInt activity, roleForIndex, deviceClass; D_IdxToBool connected;
        D_BoolProp boolProp; D_FloatProp floatProp; D_IntProp intProp; D_StringProp stringProp;
        IntPtr poseBuf = IntPtr.Zero, strBuf = IntPtr.Zero;
        bool initialized;
        public byte[] PoseBytes = new byte[MaxDevices * PoseSize];

        public static string InitErrorName(int e)
        {
            switch (e)
            {
                case 0: return "None";
                case -1: return "openvr_api.dll could not be loaded";
                case 100: return "Init_InstallationNotFound (SteamVR not installed)";
                case 105: return "Init_InterfaceNotFound (SteamVR too old for " + InterfaceVersion + " - update SteamVR)";
                case 108: return "Init_HmdNotFound (no headset detected by SteamVR)";
                case 109: return "Init_NotInitialized";
                case 121: return "Init_NoServerForBackgroundApp (SteamVR is not running - start VR first)";
                case 126: return "Init_HmdNotFoundPresenceFailed (no headset detected)";
                default: return "OpenVR init error " + e;
            }
        }

        T Fn<T>(IntPtr table, int slot) where T : class
        {
            IntPtr fp = Marshal.ReadIntPtr(table, slot * IntPtr.Size);
            if (fp == IntPtr.Zero) throw new InvalidOperationException("Null function pointer at slot " + slot);
            return (T)(object)Marshal.GetDelegateForFunctionPointer(fp, typeof(T));
        }

        // Returns 0 on success or an EVRInitError code (-1 = dll not loadable, -2 = sanity check failed).
        public int Init(string dllPath)
        {
            if (IntPtr.Size != 8) return -1;
            if (Native.LoadLibrary(dllPath) == IntPtr.Zero) return -1;
            int err = 0;
            Native.VR_InitInternal2(ref err, 3 /* VRApplication_Background */, IntPtr.Zero);
            if (err != 0) return err;
            initialized = true;
            IntPtr table = Native.VR_GetGenericInterface("FnTable:" + InterfaceVersion, ref err);
            if (err != 0 || table == IntPtr.Zero) { Dispose(); return err != 0 ? err : 105; }
            getPoses     = Fn<D_GetPoses>(table, SlotGetPoses);
            activity     = Fn<D_IdxToInt>(table, SlotActivity);
            roleForIndex = Fn<D_IdxToInt>(table, SlotRoleForIndex);
            deviceClass  = Fn<D_IdxToInt>(table, SlotClass);
            connected    = Fn<D_IdxToBool>(table, SlotConnected);
            boolProp     = Fn<D_BoolProp>(table, SlotBool);
            floatProp    = Fn<D_FloatProp>(table, SlotFloat);
            intProp      = Fn<D_IntProp>(table, SlotInt32);
            stringProp   = Fn<D_StringProp>(table, SlotString);
            poseBuf = Marshal.AllocHGlobal(MaxDevices * PoseSize);
            strBuf = Marshal.AllocHGlobal(1024);
            // Sanity check the binding: classes must be 0..5 and the headset's
            // tracking-system name must be printable text.
            for (uint i = 0; i < 8; i++)
            {
                int c = deviceClass(i);
                if (c < 0 || c > 5) { Dispose(); return -2; }
            }
            if (deviceClass(0) == 1)
            {
                string sys = GetString(0, Prop_TrackingSystemName);
                for (int k = 0; k < sys.Length; k++) if (sys[k] < 32 || sys[k] > 126) { Dispose(); return -2; }
            }
            return 0;
        }

        public void ReadPoses()
        {
            getPoses(1 /* TrackingUniverseStanding */, 0f, poseBuf, (uint)MaxDevices);
            Marshal.Copy(poseBuf, PoseBytes, 0, PoseBytes.Length);
        }

        public int DeviceClass(uint i) { return deviceClass(i); }
        public bool IsConnected(uint i) { return connected(i); }
        public int Role(uint i) { return roleForIndex(i); }
        public int Activity(uint i) { return activity(i); }

        public string GetString(uint i, int prop)
        {
            int err = 0;
            uint n = stringProp(i, prop, strBuf, 1024, ref err);
            if (err != 0 || n == 0) return "";
            return Marshal.PtrToStringAnsi(strBuf) ?? "";
        }
        public float GetFloat(uint i, int prop, float dflt) { int err = 0; float v = floatProp(i, prop, ref err); return err == 0 ? v : dflt; }
        public bool GetBool(uint i, int prop) { int err = 0; bool v = boolProp(i, prop, ref err); return err == 0 && v; }

        public void Dispose()
        {
            if (initialized) { try { Native.VR_ShutdownInternal(); } catch { } initialized = false; }
            if (poseBuf != IntPtr.Zero) { Marshal.FreeHGlobal(poseBuf); poseBuf = IntPtr.Zero; }
            if (strBuf != IntPtr.Zero) { Marshal.FreeHGlobal(strBuf); strBuf = IntPtr.Zero; }
        }
    }

    // ------------------------------------------------------------------ model
    public class DeviceInfo
    {
        public int Index; public int Class;
        public string Kind = "", Name = "", Role = "", Model = "", Serial = "", TrackingSystem = "", Manufacturer = "", ControllerType = "";
        public float Battery = -1f; public bool Charging; public bool Wireless;
        public bool IsLighthouse { get { return TrackingSystem != null && TrackingSystem.ToLowerInvariant().Contains("lighthouse"); } }
        public bool IsBaseStation { get { return Class == 4; } }
        public bool IsHeadset { get { return Class == 1; } }
    }

    public class TrackEvent
    {
        public long Id; public double T; public int Device; public string DeviceName = "";
        public string Type = "";        // jump | spike | lost | freeze | mark
        public double Magnitude;        // cm for jump/spike(m/s), seconds for lost/freeze
        public double[] Pos; public double[] Delta;
        public string Cause = "";       // headset | calibration | optical | playspace | occlusion | all_lost | radio | user
        public string Detail = ""; public string Test = "";
    }

    public class DeviceState
    {
        public DeviceInfo Info;
        public double[] P = new double[3], V = new double[3], W = new double[3];
        public double[] Q = new double[] { 0, 0, 0, 1 };
        public double[] FirstP;
        public int Result; public bool Valid, Connected; public double LastT = -1;
        public bool Still; public double JitterMm = -1; public double JitterSumMm; public int JitterCount; public double JitterMaxMm;
        public int Jumps, Spikes, Dropouts, Freezes; public double LostSeconds, FrozenSeconds, MaxJumpCm;
        public string Status = "unknown";
        // test accumulators
        public int TJumps, TDropouts, TFreezes, TSpikes; public double TLost, TJitterSum, TJitterMax; public int TJitterCount; public double TMovingSec;
        internal List<double[]> Window = new List<double[]>();
        internal List<double[]> Trail = new List<double[]>();
        internal double LastTrailT = -1, LastJitterAccT = -1, LastJumpT = -10, LastSpikeT = -10;
        internal long LastHash; internal double SameSince = -1; internal bool InFreeze; internal TrackEvent FreezeEvent;
        internal bool InLost; internal double LostStart;
        public double JitterAvgMm { get { return JitterCount > 0 ? JitterSumMm / JitterCount : -1; } }
        public double DriftCm { get { if (FirstP == null) return 0; return Vec.Dist(P, FirstP) * 100.0; } }
    }

    public static class Vec
    {
        public static double Len(double[] a) { return Math.Sqrt(a[0] * a[0] + a[1] * a[1] + a[2] * a[2]); }
        public static double Dist(double[] a, double[] b) { double x = a[0] - b[0], y = a[1] - b[1], z = a[2] - b[2]; return Math.Sqrt(x * x + y * y + z * z); }
        public static double[] Sub(double[] a, double[] b) { return new double[] { a[0] - b[0], a[1] - b[1], a[2] - b[2] }; }
        public static double[] Copy(double[] a) { return new double[] { a[0], a[1], a[2] }; }
    }

    // ------------------------------------------------------------------ analyzer
    public class Analyzer
    {
        // thresholds (see CLAUDE.md "Debug VR")
        public double JumpCm = 2.5;          // position vs velocity-prediction error that counts as a jump
        public double BaseStationMoveCm = 1.0;
        public double StillSpeed = 0.03;     // m/s
        public double StillAngular = 0.25;   // rad/s
        public double FreezeSec = 0.3;
        public double GroupSec = 0.08;       // jumps this close together are one incident
        public double CommonTolCm = 1.5;
        public double MaxHandSpeed = 15, MaxTrackerSpeed = 8, MaxHeadSpeed = 5;  // m/s, above = unphysical spike

        public Dictionary<int, DeviceState> Devices = new Dictionary<int, DeviceState>();
        public List<TrackEvent> Events = new List<TrackEvent>();
        public Dictionary<string, int> CauseCounts = new Dictionary<string, int>();
        List<TrackEvent> pending = new List<TrackEvent>();
        long nextId = 1;
        public double Now;

        public string ActiveTest = ""; public double TestStart, TestEnd;
        public List<string> TestResultsJson = new List<string>();
        public List<TestRun> TestRuns = new List<TestRun>();      // same results, for the Start VR app

        public DeviceState SetDevice(DeviceInfo info)
        {
            DeviceState s;
            if (!Devices.TryGetValue(info.Index, out s)) { s = new DeviceState(); Devices[info.Index] = s; }
            s.Info = info;
            return s;
        }
        public void RemoveDevice(int idx) { Devices.Remove(idx); }

        public void Reset()
        {
            Events.Clear(); pending.Clear(); CauseCounts.Clear();
            foreach (DeviceState s in Devices.Values)
            {
                s.Jumps = s.Spikes = s.Dropouts = s.Freezes = 0; s.LostSeconds = s.FrozenSeconds = s.MaxJumpCm = 0;
                s.JitterSumMm = 0; s.JitterCount = 0; s.JitterMaxMm = 0; s.FirstP = s.Valid ? Vec.Copy(s.P) : null;
            }
        }

        void Count(string cause) { int n; CauseCounts.TryGetValue(cause, out n); CauseCounts[cause] = n + 1; }

        TrackEvent AddEvent(double t, DeviceState s, string type, double mag, double[] pos, double[] delta)
        {
            TrackEvent e = new TrackEvent();
            e.Id = nextId++; e.T = t; e.Device = s.Info.Index; e.DeviceName = s.Info.Name; e.Type = type; e.Magnitude = mag;
            e.Pos = pos != null ? Vec.Copy(pos) : null; e.Delta = delta; e.Test = ActiveTest;
            Events.Add(e);
            if (Events.Count > 3000) Events.RemoveRange(0, 500);
            return e;
        }

        public void Feed(int idx, double t, double[] p, double[] q, double[] v, double[] w, int result, bool valid, bool connected, long hash)
        {
            Now = t;
            DeviceState s;
            if (!Devices.TryGetValue(idx, out s) || s.Info == null) return;
            bool ok = connected && valid && result == 200;
            bool isRef = s.Info.IsBaseStation;
            bool testOn = ActiveTest.Length > 0;
            double dt = s.LastT < 0 ? 0 : t - s.LastT;

            // ---- lost tracking (connected but not OK)
            if (connected && !ok)
            {
                if (!s.InLost) { s.InLost = true; s.LostStart = t; }
            }
            else if (s.InLost)
            {
                s.InLost = false;
                double dur = t - s.LostStart;
                s.LostSeconds += dur; if (testOn) s.TLost += dur;
                if (dur >= 0.05 && connected)
                {
                    s.Dropouts++; if (testOn) s.TDropouts++;
                    TrackEvent e = AddEvent(s.LostStart, s, "lost", dur, s.P, null);
                    // how many other lighthouse devices lost tracking at about the same time?
                    int together = 1;
                    foreach (DeviceState o in Devices.Values)
                    {
                        if (o == s || o.Info.IsBaseStation || !o.Info.IsLighthouse) continue;
                        if (o.InLost && Math.Abs(o.LostStart - s.LostStart) < 0.25) together++;
                        else
                        {
                            for (int k = Events.Count - 2; k >= 0 && k >= Events.Count - 40; k--)
                            {
                                TrackEvent pe = Events[k];
                                if (pe.Type == "lost" && pe.Device == o.Info.Index && Math.Abs(pe.T - s.LostStart) < 0.25) { together++; break; }
                            }
                        }
                    }
                    e.Cause = (s.Info.IsLighthouse && together >= 2) ? "all_lost" : (s.Info.IsHeadset ? "headset" : "occlusion");
                    e.Detail = together >= 2 ? (together + " devices lost tracking together") : "";
                    // one incident = one count, however many devices it hit
                    bool counted = false;
                    if (e.Cause == "all_lost")
                        for (int k = Events.Count - 2; k >= 0 && k >= Events.Count - 40; k--)
                            if (Events[k].Cause == "all_lost" && Math.Abs(Events[k].T - e.T) < 0.25) { counted = true; break; }
                    if (!counted) Count(e.Cause);
                }
                s.LastT = -1; dt = 0;   // no jump detection across a tracking gap
            }

            if (ok)
            {
                // ---- jumps: position vs. velocity prediction
                if (s.LastT >= 0 && dt > 0 && dt <= 0.05)
                {
                    if (!isRef)
                    {
                        double[] pred = new double[3];
                        for (int k = 0; k < 3; k++) pred[k] = s.P[k] + 0.5 * (s.V[k] + v[k]) * dt;
                        double errCm = Vec.Dist(p, pred) * 100.0;
                        if (errCm > JumpCm && t - s.LastJumpT > 0.12)
                        {
                            s.Jumps++; if (testOn) s.TJumps++;
                            if (errCm > s.MaxJumpCm) s.MaxJumpCm = errCm;
                            s.LastJumpT = t;
                            TrackEvent e = AddEvent(t, s, "jump", errCm, p, Vec.Sub(p, pred));
                            pending.Add(e);
                        }
                        double sp = Vec.Len(v);
                        double lim = s.Info.IsHeadset ? MaxHeadSpeed : (s.Info.Class == 2 ? MaxHandSpeed : MaxTrackerSpeed);
                        if (sp > lim && t - s.LastSpikeT > 0.3)
                        {
                            s.Spikes++; if (testOn) s.TSpikes++; s.LastSpikeT = t;
                            TrackEvent e = AddEvent(t, s, "spike", sp, p, null);
                            pending.Add(e);
                        }
                    }
                    else
                    {
                        double movedCm = Vec.Dist(p, s.P) * 100.0;
                        if (movedCm > BaseStationMoveCm && t - s.LastJumpT > 0.12)
                        {
                            s.Jumps++; s.LastJumpT = t;
                            TrackEvent e = AddEvent(t, s, "jump", movedCm, p, Vec.Sub(p, s.P));
                            pending.Add(e);
                        }
                    }
                }

                // ---- frozen pose (radio / dongle dropout)
                if (!isRef)
                {
                    if (hash == s.LastHash && s.LastT >= 0)
                    {
                        if (s.SameSince < 0) s.SameSince = s.LastT;
                        if (!s.InFreeze && t - s.SameSince >= FreezeSec)
                        {
                            s.InFreeze = true; s.Freezes++; if (testOn) s.TFreezes++;
                            s.FreezeEvent = AddEvent(s.SameSince, s, "freeze", t - s.SameSince, p, null);
                            s.FreezeEvent.Cause = "radio"; Count("radio");
                        }
                        if (s.InFreeze && s.FreezeEvent != null) s.FreezeEvent.Magnitude = t - s.SameSince;
                    }
                    else
                    {
                        if (s.InFreeze) s.FrozenSeconds += t - s.SameSince;
                        s.InFreeze = false; s.SameSince = -1; s.FreezeEvent = null;
                    }
                }

                // ---- stillness + jitter
                s.Window.Add(new double[] { t, p[0], p[1], p[2], Vec.Len(v), Vec.Len(w) });
                int cut = 0; while (cut < s.Window.Count && t - s.Window[cut][0] > 0.75) cut++;
                if (cut > 0) s.Window.RemoveRange(0, cut);
                bool still = s.Window.Count >= 10 && (t - s.Window[0][0]) >= 0.5;
                if (still) for (int k = 0; k < s.Window.Count; k++) if (s.Window[k][4] > StillSpeed || s.Window[k][5] > StillAngular) { still = false; break; }
                s.Still = still;
                if (testOn && !still && !isRef) s.TMovingSec += dt;
                if (still && !isRef)
                {
                    double mx = 0, my = 0, mz = 0; int n = s.Window.Count;
                    for (int k = 0; k < n; k++) { mx += s.Window[k][1]; my += s.Window[k][2]; mz += s.Window[k][3]; }
                    mx /= n; my /= n; mz /= n;
                    double ss = 0;
                    for (int k = 0; k < n; k++) { double dx = s.Window[k][1] - mx, dy = s.Window[k][2] - my, dz = s.Window[k][3] - mz; ss += dx * dx + dy * dy + dz * dz; }
                    s.JitterMm = Math.Sqrt(ss / n) * 1000.0;
                    if (t - s.LastJitterAccT >= 0.25)
                    {
                        s.LastJitterAccT = t;
                        s.JitterSumMm += s.JitterMm; s.JitterCount++; if (s.JitterMm > s.JitterMaxMm) s.JitterMaxMm = s.JitterMm;
                        if (testOn) { s.TJitterSum += s.JitterMm; s.TJitterCount++; if (s.JitterMm > s.TJitterMax) s.TJitterMax = s.JitterMm; }
                    }
                }
                else s.JitterMm = -1;

                // ---- trail (30 Hz, last 4 s)
                if (t - s.LastTrailT >= 0.033)
                {
                    s.LastTrailT = t;
                    s.Trail.Add(new double[] { t, p[0], p[1], p[2] });
                    int c2 = 0; while (c2 < s.Trail.Count && t - s.Trail[c2][0] > 4.0) c2++;
                    if (c2 > 0) s.Trail.RemoveRange(0, c2);
                }

                if (s.FirstP == null) s.FirstP = Vec.Copy(p);
                s.P = Vec.Copy(p); s.V = Vec.Copy(v); s.W = Vec.Copy(w);
                if (q != null) s.Q = new double[] { q[0], q[1], q[2], q[3] };
                s.LastT = t;
            }
            s.LastHash = hash;
            s.Result = result; s.Valid = valid; s.Connected = connected;
            s.Status = !connected ? "disconnected" : (s.InFreeze ? "frozen" : (ok ? "ok" : (result == 201 || result == 101 ? "out_of_range" : (result == 300 ? "rotation_only" : "not_tracking"))));
        }

        // Classify grouped jump incidents. Call regularly (every few ms is fine).
        public void Flush(double t)
        {
            Now = t;
            if (ActiveTest.Length > 0 && t >= TestEnd) StopTest(t);
            pending.Sort(delegate(TrackEvent a, TrackEvent b) { return a.T.CompareTo(b.T); });
            while (pending.Count > 0 && t - pending[0].T > GroupSec + 0.02)
            {
                double t0 = pending[0].T;
                List<TrackEvent> group = new List<TrackEvent>();
                for (int k = 0; k < pending.Count; k++) if (pending[k].T - t0 <= GroupSec) group.Add(pending[k]);
                foreach (TrackEvent e in group) pending.Remove(e);
                Classify(group);
            }
        }

        void Classify(List<TrackEvent> group)
        {
            List<TrackEvent> hmd = new List<TrackEvent>(), lh = new List<TrackEvent>(), other = new List<TrackEvent>();
            int lhRefJumps = 0;
            foreach (TrackEvent e in group)
            {
                DeviceState s; if (!Devices.TryGetValue(e.Device, out s)) continue;
                if (e.Type != "jump") { other.Add(e); continue; }       // spikes are judged below
                if (s.Info.IsHeadset) hmd.Add(e);
                else if (s.Info.IsLighthouse) { lh.Add(e); if (s.Info.IsBaseStation) lhRefJumps++; }
                else other.Add(e);
            }
            int activeLh = 0;
            foreach (DeviceState s in Devices.Values)
                if (s.Info.IsLighthouse && !s.Info.IsBaseStation && s.Connected && s.Valid && s.Result == 200) activeLh++;
            int lhDeviceJumps = lh.Count - lhRefJumps;
            bool common = lh.Count >= 2 && SimilarDeltas(lh, null);
            int need = Math.Max(2, (int)Math.Ceiling(0.8 * activeLh));

            if (hmd.Count > 0 && common && lhDeviceJumps >= Math.Max(1, need - 1) && SimilarDeltas(lh, hmd[0].Delta))
            {
                Label(group, "playspace", "Headset and all lighthouse devices moved by the same amount (" + Fmt(Vec.Len(hmd[0].Delta) * 100) + " cm)");
                return;
            }
            if (common && (lhDeviceJumps >= need || lhRefJumps >= 1))
            {
                // one incident = one count
                foreach (TrackEvent e in lh) { e.Cause = "calibration"; e.Detail = lh.Count + " lighthouse devices shifted together by " + Fmt(MeanLen(lh)) + " cm"; }
                Count("calibration");
                foreach (TrackEvent e in hmd) { e.Cause = "headset"; }
                if (hmd.Count > 0) Count("headset");
                foreach (TrackEvent e in other) { e.Cause = e.Type == "spike" ? "calibration" : "other_tracking"; }
                return;
            }
            foreach (TrackEvent e in hmd) { e.Cause = "headset"; e.Detail = lh.Count == 0 ? "Only the headset jumped (lighthouse devices were steady)" : ""; }
            if (hmd.Count > 0) Count("headset");
            foreach (TrackEvent e in lh) { e.Cause = "optical"; e.Detail = "Only this device jumped"; Count("optical"); }
            foreach (TrackEvent e in other)
            {
                DeviceState s; Devices.TryGetValue(e.Device, out s);
                if (s != null && s.Info.IsHeadset) e.Cause = "headset";
                else if (s != null && s.Info.IsLighthouse) e.Cause = "optical";
                else e.Cause = "other_tracking";
                Count(e.Cause);
            }
        }

        void Label(List<TrackEvent> group, string cause, string detail)
        {
            foreach (TrackEvent e in group) { e.Cause = cause; e.Detail = detail; }
            Count(cause);
        }

        bool SimilarDeltas(List<TrackEvent> list, double[] reference)
        {
            double[] m = new double[3]; int n = 0;
            foreach (TrackEvent e in list) { if (e.Delta == null) continue; for (int k = 0; k < 3; k++) m[k] += e.Delta[k]; n++; }
            if (n == 0) return false;
            for (int k = 0; k < 3; k++) m[k] /= n;
            if (reference != null) { if (Vec.Dist(m, reference) > Math.Max(CommonTolCm / 100.0, 0.35 * Vec.Len(m))) return false; }
            double tol = Math.Max(CommonTolCm / 100.0, 0.35 * Vec.Len(m));
            foreach (TrackEvent e in list) if (e.Delta != null && Vec.Dist(e.Delta, m) > tol) return false;
            return true;
        }

        static double MeanLen(List<TrackEvent> list)
        {
            double sum = 0; int n = 0;
            foreach (TrackEvent e in list) if (e.Delta != null) { sum += Vec.Len(e.Delta) * 100.0; n++; }
            return n > 0 ? sum / n : 0;
        }

        public TrackEvent Mark(double t)
        {
            DeviceState any = null; foreach (DeviceState s in Devices.Values) { any = s; break; }
            TrackEvent e = new TrackEvent();
            e.Id = nextId++; e.T = t; e.Device = -1; e.DeviceName = "YOU"; e.Type = "mark"; e.Cause = "user"; e.Test = ActiveTest;
            StringBuilder sb = new StringBuilder();
            foreach (TrackEvent o in Events)
                if (o.Type != "mark" && Math.Abs(o.T - t) <= 2.0) sb.Append(o.DeviceName).Append(' ').Append(o.Type).Append(" (").Append(o.Cause).Append("); ");
            e.Detail = sb.Length > 0 ? "Within 2 s: " + sb.ToString() : "Nothing detected within 2 s - may be a rendering / frame-rate problem, not tracking";
            Events.Add(e);
            return e;
        }

        // ---- guided tests
        public void StartTest(string name, double seconds, double t)
        {
            if (ActiveTest.Length > 0) StopTest(t);
            ActiveTest = name; TestStart = t; TestEnd = t + seconds;
            foreach (DeviceState s in Devices.Values)
            { s.TJumps = s.TDropouts = s.TFreezes = s.TSpikes = 0; s.TLost = s.TJitterSum = s.TJitterMax = s.TMovingSec = 0; s.TJitterCount = 0; }
        }

        public void StopTest(double t)
        {
            if (ActiveTest.Length == 0) return;
            string name = ActiveTest; ActiveTest = "";
            TestRun run = new TestRun(); run.Name = name;
            StringBuilder sb = new StringBuilder();
            sb.Append("{\"name\":").Append(J.Str(name)).Append(",\"start\":").Append(J.Num(TestStart)).Append(",\"end\":").Append(J.Num(t)).Append(",\"devices\":[");
            bool first = true;
            foreach (DeviceState s in Devices.Values)
            {
                if (s.Info.IsBaseStation) continue;
                double jit = s.TJitterCount > 0 ? s.TJitterSum / s.TJitterCount : -1;
                string verdict = TestVerdict(name, s, jit, t - TestStart);
                run.Index.Add(s.Info.Index); run.DeviceName.Add(s.Info.Name); run.Verdict.Add(verdict);
                if (!first) sb.Append(','); first = false;
                sb.Append("{\"index\":").Append(s.Info.Index).Append(",\"name\":").Append(J.Str(s.Info.Name))
                  .Append(",\"jumps\":").Append(s.TJumps).Append(",\"spikes\":").Append(s.TSpikes).Append(",\"dropouts\":").Append(s.TDropouts)
                  .Append(",\"freezes\":").Append(s.TFreezes).Append(",\"lostSec\":").Append(J.Num(s.TLost))
                  .Append(",\"jitterMm\":").Append(J.Num(jit)).Append(",\"jitterMaxMm\":").Append(J.Num(s.TJitterMax))
                  .Append(",\"movingSec\":").Append(J.Num(s.TMovingSec)).Append(",\"verdict\":").Append(J.Str(verdict)).Append('}');
            }
            sb.Append("]}");
            TestResultsJson.Add(sb.ToString());
            TestRuns.Add(run);
        }

        static string TestVerdict(string test, DeviceState s, double jit, double dur)
        {
            List<string> v = new List<string>();
            if (test != "walk" && s.TMovingSec > Math.Max(2.0, dur * 0.2)) v.Add("MOVED during the test - repeat with it resting");
            if (s.TFreezes > 0) v.Add(s.TFreezes + " freeze(s): wireless/dongle dropout");
            if (s.TDropouts > 0) v.Add(s.TDropouts + " tracking loss(es)");
            if (s.TJumps > 0) v.Add(s.TJumps + " jump(s)" + (test == "walk" ? "" : " while still: reflections / interference / occlusion"));
            if (s.TSpikes > 0) v.Add(s.TSpikes + " velocity spike(s)");
            if (test != "walk" && jit >= 0)
            {
                if (jit > 1.0) v.Add("noisy: " + Fmt(jit) + " mm jitter (good is < 0.5 mm)");
                else if (jit > 0.5) v.Add("slightly noisy: " + Fmt(jit) + " mm");
            }
            if (v.Count == 0) return jit >= 0 ? "solid (" + Fmt(jit) + " mm jitter)" : "no problems seen";
            return string.Join("; ", v.ToArray());
        }

        static string Fmt(double d) { return d.ToString("0.0", CultureInfo.InvariantCulture); }

        // ---- diagnosis: ranked findings with advice
        public string DiagnosisJson()
        {
            List<string[]> items = Diagnosis();
            StringBuilder sb = new StringBuilder("[");
            for (int i = 0; i < items.Count; i++)
            {
                if (i > 0) sb.Append(',');
                sb.Append("{\"severity\":").Append(J.Str(items[i][1])).Append(",\"title\":").Append(J.Str(items[i][2]))
                  .Append(",\"key\":").Append(J.Str(items[i][3])).Append(",\"device\":").Append(J.Str(items[i][4]))
                  .Append(",\"evidence\":").Append(J.Str(items[i][5])).Append(",\"advice\":").Append(J.Str(items[i][6])).Append('}');
            }
            sb.Append(']');
            return sb.ToString();
        }

        // Ranked findings: each = { score, severity, title, key, device, evidence, advice }, most important first.
        public List<string[]> Diagnosis()
        {
            List<string[]> items = new List<string[]>();
            int headset = Get("headset"), calib = Get("calibration"), optical = Get("optical"), play = Get("playspace"),
                radio = Get("radio"), allLost = Get("all_lost"), occl = Get("occlusion");
            if (headset > 0)
                items.Add(new string[] { (headset * 10).ToString(), headset >= 3 ? "high" : "medium", "Headset (Focus Vision) tracking jumps", "headset", "",
                    headset + " time(s) only the headset jumped while the lighthouse devices were steady. Everything you see moves, so your hands and body seem to dart.",
                    "Improve the headset's camera tracking: brighter, even lighting; no direct sunlight; add visual detail to bare walls; cover mirrors, windows and large screens; clean the headset cameras; avoid re-centering. Then re-check Space Calibrator." });
            if (calib > 0)
                items.Add(new string[] { (calib * 9).ToString(), calib >= 3 ? "high" : "medium", "Space Calibrator alignment changing", "calibration", "",
                    calib + " time(s) all lighthouse devices (controllers, trackers, base stations) shifted together relative to the headset.",
                    "If Continuous Calibration is on, it is correcting drift; big or frequent corrections mean the headset's own tracking is drifting (see headset advice) or the reference tracker is loose. Mount the calibration tracker rigidly on the headset. If continuous calibration is off, redo the calibration." });
            if (play > 0)
                items.Add(new string[] { (play * 9).ToString(), "high", "Whole playspace moved", "playspace", "",
                    play + " time(s) the headset and every lighthouse device moved together by the same amount.",
                    "Something moved the playspace: OVR Advanced Settings (Space Drag, Space Turn, offsets, gravity) on a button binding, or a SteamVR re-center / room setup. Check OVR Advanced Settings' Motion and Offsets pages and your bindings." });
            foreach (DeviceState s in Devices.Values)
            {
                int n = 0; foreach (TrackEvent e in Events) if (e.Device == s.Info.Index && e.Cause == "optical") n++;
                if (n > 0)
                    items.Add(new string[] { (n * 8).ToString(), n >= 3 ? "high" : "medium", "Lighthouse glitches on " + s.Info.Name, "optical", s.Info.Name,
                        n + " jump(s) on this device alone (others were steady). Largest " + Fmt(s.MaxJumpCm) + " cm.",
                        "Typical causes: reflections (mirrors, windows, glossy floors/furniture, TV screens), the device being blocked from the base stations, or IR interference. Run the Walk test to see WHERE it happens; cover reflective surfaces there." });
                if (s.Freezes > 0)
                    items.Add(new string[] { (s.Freezes * 7).ToString(), "medium", "Wireless dropouts on " + s.Info.Name, "radio", s.Info.Name,
                        s.Freezes + " time(s) the pose stopped updating (" + Fmt(s.FrozenSeconds) + " s total).",
                        "Radio problem, not optical: put every dongle on a USB extension cable in view of the play area, spread the dongles apart (not all in one hub), away from the PC case and Wi-Fi router; check the battery." });
                if (s.JitterAvgMm > 1.0 && !s.Info.IsBaseStation)
                    items.Add(new string[] { ((int)(s.JitterAvgMm * 4)).ToString(), s.JitterAvgMm > 2.0 ? "medium" : "low", "Noisy tracking on " + s.Info.Name, "noise", s.Info.Name,
                        "Average jitter while still: " + Fmt(s.JitterAvgMm) + " mm (good lighthouse tracking is < 0.5 mm).",
                        "Usually reflections, a base station too far / at a bad angle, or a dirty / scratched device. Do the Still test with the device where you play." });
                if (s.Info.Battery >= 0 && s.Info.Battery < 0.15 && !s.Info.Charging)
                    items.Add(new string[] { "6", "medium", "Low battery: " + s.Info.Name, "battery", s.Info.Name, "Battery " + (int)(s.Info.Battery * 100) + "%.", "Charge it - low batteries cause dropouts." });
                if (s.Info.IsBaseStation && s.DriftCm > 2.0)
                    items.Add(new string[] { ((int)s.DriftCm * 2).ToString(), "medium", "Base station appears to move: " + s.Info.Name, "basedrift", s.Info.Name,
                        "It has drifted " + Fmt(s.DriftCm) + " cm in the headset's space since the session started.",
                        "Base stations are fixed, so the alignment between the headset and lighthouse tracking has drifted (Space Calibrator / headset tracking), the playspace was moved (OVR Advanced Settings / re-center), or the base station is not mounted firmly." });
            }
            if (allLost > 0)
                items.Add(new string[] { (allLost * 8).ToString(), "high", "All lighthouse devices lost tracking together", "all_lost", "",
                    allLost + " time(s) several lighthouse devices lost tracking at the same moment.",
                    "Base station problem: check power, that both are visible and not knocked, set to the same channel mode (2.0), and that nothing blocks them. Sunlight can blind them too." });
            if (occl > 0)
                items.Add(new string[] { (occl * 3).ToString(), "low", "Single-device tracking losses", "occlusion", "",
                    occl + " short loss(es) on individual devices.",
                    "Normal occasionally (body blocking the base stations). If frequent, add a base station or move them higher / to opposite corners." });
            items.Sort(delegate(string[] a, string[] b) { return int.Parse(b[0]).CompareTo(int.Parse(a[0])); });
            return items;
        }

        int Get(string cause) { int n; CauseCounts.TryGetValue(cause, out n); return n; }

        // ---- JSON
        public string StateJson(int maxEvents, bool trails)
        {
            StringBuilder sb = new StringBuilder();
            sb.Append("{\"t\":").Append(J.Num(Now)).Append(",\"test\":{\"active\":").Append(J.Str(ActiveTest))
              .Append(",\"remaining\":").Append(J.Num(ActiveTest.Length > 0 ? Math.Max(0, TestEnd - Now) : 0)).Append("},\"devices\":[");
            bool first = true;
            List<int> keys = new List<int>(Devices.Keys); keys.Sort();
            foreach (int k in keys)
            {
                DeviceState s = Devices[k]; DeviceInfo i = s.Info;
                if (!first) sb.Append(','); first = false;
                sb.Append("{\"index\":").Append(i.Index).Append(",\"class\":").Append(i.Class).Append(",\"kind\":").Append(J.Str(i.Kind))
                  .Append(",\"name\":").Append(J.Str(i.Name)).Append(",\"role\":").Append(J.Str(i.Role)).Append(",\"model\":").Append(J.Str(i.Model))
                  .Append(",\"serial\":").Append(J.Str(i.Serial)).Append(",\"system\":").Append(J.Str(i.TrackingSystem))
                  .Append(",\"lighthouse\":").Append(i.IsLighthouse ? "true" : "false")
                  .Append(",\"battery\":").Append(J.Num(i.Battery)).Append(",\"charging\":").Append(i.Charging ? "true" : "false")
                  .Append(",\"status\":").Append(J.Str(s.Status)).Append(",\"result\":").Append(s.Result)
                  .Append(",\"p\":").Append(J.Arr(s.P)).Append(",\"q\":").Append(J.Arr(s.Q)).Append(",\"speed\":").Append(J.Num(Vec.Len(s.V)))
                  .Append(",\"still\":").Append(s.Still ? "true" : "false").Append(",\"jitterMm\":").Append(J.Num(s.JitterMm))
                  .Append(",\"jitterAvgMm\":").Append(J.Num(s.JitterAvgMm)).Append(",\"jitterMaxMm\":").Append(J.Num(s.JitterMaxMm))
                  .Append(",\"jumps\":").Append(s.Jumps).Append(",\"spikes\":").Append(s.Spikes).Append(",\"dropouts\":").Append(s.Dropouts)
                  .Append(",\"freezes\":").Append(s.Freezes).Append(",\"lostSec\":").Append(J.Num(s.LostSeconds))
                  .Append(",\"maxJumpCm\":").Append(J.Num(s.MaxJumpCm)).Append(",\"driftCm\":").Append(J.Num(s.DriftCm));
                if (trails)
                {
                    sb.Append(",\"trail\":[");
                    for (int n = 0; n < s.Trail.Count; n++) { if (n > 0) sb.Append(','); sb.Append('[').Append(J.Num(s.Trail[n][1])).Append(',').Append(J.Num(s.Trail[n][2])).Append(',').Append(J.Num(s.Trail[n][3])).Append(']'); }
                    sb.Append(']');
                }
                sb.Append('}');
            }
            sb.Append("],\"causes\":{");
            first = true;
            foreach (KeyValuePair<string, int> kv in CauseCounts) { if (!first) sb.Append(','); first = false; sb.Append(J.Str(kv.Key)).Append(':').Append(kv.Value); }
            sb.Append("},\"events\":[");
            int start = Math.Max(0, Events.Count - maxEvents);
            for (int n = start; n < Events.Count; n++) { if (n > start) sb.Append(','); EventJson(sb, Events[n]); }
            sb.Append("],\"tests\":[").Append(string.Join(",", TestResultsJson.ToArray())).Append("],\"diagnosis\":").Append(DiagnosisJson()).Append('}');
            return sb.ToString();
        }

        static void EventJson(StringBuilder sb, TrackEvent e)
        {
            sb.Append("{\"id\":").Append(e.Id).Append(",\"t\":").Append(J.Num(e.T)).Append(",\"device\":").Append(e.Device)
              .Append(",\"deviceName\":").Append(J.Str(e.DeviceName)).Append(",\"type\":").Append(J.Str(e.Type))
              .Append(",\"magnitude\":").Append(J.Num(e.Magnitude)).Append(",\"cause\":").Append(J.Str(e.Cause.Length > 0 ? e.Cause : "pending"))
              .Append(",\"detail\":").Append(J.Str(e.Detail)).Append(",\"test\":").Append(J.Str(e.Test))
              .Append(",\"pos\":").Append(e.Pos != null ? J.Arr(e.Pos) : "null").Append('}');
        }
    }

    public class TestRun
    {
        public string Name = "";
        public List<int> Index = new List<int>();
        public List<string> DeviceName = new List<string>(), Verdict = new List<string>();
    }

    public static class J
    {
        public static string Num(double d)
        {
            if (double.IsNaN(d) || double.IsInfinity(d)) return "null";
            return Math.Round(d, 5).ToString("0.#####", CultureInfo.InvariantCulture);
        }
        public static string Arr(double[] a)
        {
            StringBuilder sb = new StringBuilder("[");
            for (int i = 0; i < a.Length; i++) { if (i > 0) sb.Append(','); sb.Append(Num(a[i])); }
            return sb.Append(']').ToString();
        }
        public static string Str(string s)
        {
            if (s == null) return "null";
            StringBuilder sb = new StringBuilder("\"");
            foreach (char c in s)
            {
                switch (c)
                {
                    case '"': sb.Append("\\\""); break;
                    case '\\': sb.Append("\\\\"); break;
                    case '\n': sb.Append("\\n"); break;
                    case '\r': sb.Append("\\r"); break;
                    case '\t': sb.Append("\\t"); break;
                    default:
                        if (c < 32 || c > 126) sb.Append("\\u").Append(((int)c).ToString("x4")); else sb.Append(c);
                        break;
                }
            }
            return sb.Append('"').ToString();
        }
    }

    // ------------------------------------------------------------------ simulator
    // Synthetic headset + 2 controllers + 3 trackers + 2 base stations, with
    // injected faults of every kind, for testing the tool without hardware.
    public class Simulator
    {
        Random rnd = new Random(7);
        double[] calibOffset = new double[3], hmdOffset = new double[3], playOffset = new double[3];
        int blipDevice = -1; double blipUntil; double[] blip = new double[3];
        int lostDevice = -1; double lostUntil; bool allLost; double allLostUntil;
        int freezeDevice = -1; double freezeUntil; Dictionary<int, double[]> frozen = new Dictionary<int, double[]>();
        double nextFault = 3;
        public string LastFault = "";
        Dictionary<int, double[]> prev = new Dictionary<int, double[]>();
        double prevT = -1;

        public static DeviceInfo Make(int idx, int cls, string name, string role, string system, string model, float bat)
        {
            DeviceInfo i = new DeviceInfo(); i.Index = idx; i.Class = cls; i.Name = name; i.Role = role; i.TrackingSystem = system;
            i.Model = model; i.Serial = "SIM-" + idx; i.Battery = bat;
            i.Kind = cls == 1 ? "Headset" : cls == 2 ? "Controller" : cls == 3 ? "Tracker" : "Base station";
            return i;
        }

        public void Register(Analyzer a)
        {
            a.SetDevice(Make(0, 1, "Headset (VIVE Focus Vision)", "", "vive_hub (simulated)", "VIVE Focus Vision", 0.9f));
            a.SetDevice(Make(1, 2, "Left controller", "left", "lighthouse", "Knuckles Left", 0.8f));
            a.SetDevice(Make(2, 2, "Right controller", "right", "lighthouse", "Knuckles Right", 0.12f));
            a.SetDevice(Make(3, 3, "Tracker waist", "waist", "lighthouse", "VIVE Tracker 3.0", 0.7f));
            a.SetDevice(Make(4, 3, "Tracker left foot", "left_foot", "lighthouse", "VIVE Tracker 3.0", 0.6f));
            a.SetDevice(Make(5, 3, "Tracker right foot", "right_foot", "lighthouse", "VIVE Tracker 3.0", 0.5f));
            a.SetDevice(Make(6, 4, "Base station 1", "", "lighthouse", "Valve SR Imp", -1f));
            a.SetDevice(Make(7, 4, "Base station 2", "", "lighthouse", "Valve SR Imp", -1f));
        }

        double[] TruePos(int idx, double t, bool still)
        {
            double tt = still ? 0 : t;
            double hx = 0.6 * Math.Sin(tt * 0.4), hz = 0.5 * Math.Sin(tt * 0.27), hy = 1.65 + 0.02 * Math.Sin(tt * 1.7);
            switch (idx)
            {
                case 0: return new double[] { hx, hy, hz };
                case 1: return new double[] { hx - 0.25 + 0.2 * Math.Sin(tt * 2.1), hy - 0.45 + 0.25 * Math.Sin(tt * 1.6), hz - 0.25 + 0.15 * Math.Cos(tt * 1.9) };
                case 2: return new double[] { hx + 0.25 + 0.2 * Math.Sin(tt * 1.8 + 1), hy - 0.45 + 0.25 * Math.Sin(tt * 2.3), hz - 0.25 + 0.15 * Math.Cos(tt * 1.3) };
                case 3: return new double[] { hx, 1.0, hz + 0.05 };
                case 4: return new double[] { hx - 0.15, 0.08 + 0.05 * Math.Max(0, Math.Sin(tt * 2.4)), hz + 0.05 * Math.Sin(tt * 1.2) };
                case 5: return new double[] { hx + 0.15, 0.08 + 0.05 * Math.Max(0, Math.Sin(tt * 2.4 + 3.1)), hz - 0.05 * Math.Sin(tt * 1.2) };
                case 6: return new double[] { -2.0, 2.2, -2.0 };
                default: return new double[] { 2.0, 2.2, 2.0 };
            }
        }

        public void Step(Analyzer a, double t)
        {
            bool still = a.ActiveTest == "still" || a.ActiveTest == "ir";
            if (t >= nextFault) { InjectFault(t, a); nextFault = t + 2.5 + rnd.NextDouble() * 3.0; }
            double dt = prevT < 0 ? 0.004 : Math.Max(1e-4, t - prevT);
            for (int idx = 0; idx < 8; idx++)
            {
                double[] p = TruePos(idx, t, still);
                double[] p2 = TruePos(idx, t - 0.004, still);
                double[] v = new double[] { (p[0] - p2[0]) / 0.004, (p[1] - p2[1]) / 0.004, (p[2] - p2[2]) / 0.004 };
                bool isLh = idx >= 1;
                for (int k = 0; k < 3; k++)
                {
                    p[k] += playOffset[k];
                    if (isLh) p[k] += calibOffset[k];
                    if (idx == 0) p[k] += hmdOffset[k];
                    double noise = idx == 5 ? 0.0018 : (idx >= 6 ? 0 : 0.0002);   // right-foot tracker is noisy
                    p[k] += (rnd.NextDouble() - 0.5) * 2 * noise;
                }
                if (idx == blipDevice && t < blipUntil) for (int k = 0; k < 3; k++) p[k] += blip[k];
                int result = 200; bool valid = true;
                if ((idx == lostDevice && t < lostUntil) || (allLost && isLh && idx < 6 && t < allLostUntil)) { result = 201; valid = false; }
                double[] q = new double[] { 0, Math.Sin(t * 0.2) * 0.1, 0, 1 };
                long hash;
                if (idx == freezeDevice && t < freezeUntil)
                {
                    double[] f; if (!frozen.TryGetValue(idx, out f)) { f = p; frozen[idx] = f; }
                    p = f; hash = 4242 + idx;
                }
                else { frozen.Remove(idx); hash = BitConverter.DoubleToInt64Bits(p[0] * 7 + p[1] * 13 + p[2] * 17); }
                a.Feed(idx, t, p, q, v, new double[] { 0, 0.05, 0 }, result, valid, true, hash);
            }
            prevT = t;
        }

        void InjectFault(double t, Analyzer a)
        {
            int kind = rnd.Next(7);
            double[] d = new double[] { (rnd.NextDouble() - 0.5) * 0.16, (rnd.NextDouble() - 0.5) * 0.06, (rnd.NextDouble() - 0.5) * 0.16 };
            if (Vec.Len(d) < 0.04) d[0] += 0.05;
            switch (kind)
            {
                case 0: blipDevice = 1 + rnd.Next(5); blip = d; blipUntil = t + 0.05; LastFault = "reflection blip on device " + blipDevice; break;
                case 1: for (int k = 0; k < 3; k++) calibOffset[k] += d[k] * 0.6; LastFault = "Space Calibrator shift"; break;
                case 2: for (int k = 0; k < 3; k++) hmdOffset[k] += d[k]; LastFault = "headset relocalization"; break;
                case 3: lostDevice = 1 + rnd.Next(5); lostUntil = t + 0.6; LastFault = "occlusion on device " + lostDevice; break;
                case 4: freezeDevice = 1 + rnd.Next(5); freezeUntil = t + 0.7; LastFault = "dongle dropout on device " + freezeDevice; break;
                case 5: allLost = true; allLostUntil = t + 0.4; LastFault = "all lighthouse lost"; break;
                default: for (int k = 0; k < 3; k++) playOffset[k] += d[k]; LastFault = "playspace moved"; break;
            }
        }
    }

    // ------------------------------------------------------------------ probe (sampler + local web server)
    public class Probe
    {
        public Analyzer A = new Analyzer();
        public string Mode = "";            // live | simulate
        public string Error = "";
        public string SoftwareJson = "{}";
        public string Html = "";
        public string ReportDir = "";
        public int Port;
        public double SampleRate;
        public DateTime Started;
        OpenVRSystem vr; Simulator sim;
        Thread sampler, server; TcpListener listener;
        volatile bool running;
        readonly object gate = new object();
        Stopwatch sw = new Stopwatch();
        ManualResetEvent initDone = new ManualResetEvent(false);
        string initError = "";
        string dllPath = "";

        // Returns "" on success, otherwise a readable error.
        public string Start(string mode, string openvrDll, string htmlPath, int portFrom, string softwareJson, string reportDir)
        {
            Mode = mode; dllPath = openvrDll; ReportDir = reportDir; SoftwareJson = string.IsNullOrEmpty(softwareJson) ? "{}" : softwareJson;
            Html = File.ReadAllText(htmlPath, Encoding.UTF8);
            for (int port = portFrom; port < portFrom + 20; port++)
            {
                try { listener = new TcpListener(IPAddress.Loopback, port); listener.Start(); Port = port; break; }
                catch (SocketException) { listener = null; }
            }
            if (listener == null) return "No free local port found";
            running = true; Started = DateTime.Now; sw.Start();
            sampler = new Thread(SampleLoop); sampler.IsBackground = true; sampler.Start();
            initDone.WaitOne(15000);
            if (initError.Length > 0) { Stop(); return initError; }
            server = new Thread(ServeLoop); server.IsBackground = true; server.Start();
            return "";
        }

        void SampleLoop()
        {
            Native.timeBeginPeriod(1);
            try
            {
                if (Mode == "simulate") { sim = new Simulator(); lock (gate) sim.Register(A); }
                else
                {
                    vr = new OpenVRSystem();
                    int e = vr.Init(dllPath);
                    if (e == -2) initError = "OpenVR binding sanity check failed (unexpected SteamVR interface layout). Nothing was changed.";
                    else if (e != 0) initError = OpenVRSystem.InitErrorName(e);
                    if (initError.Length == 0) RefreshDevices(true);
                }
                initDone.Set();
                if (initError.Length > 0) return;

                double lastRefresh = 0, lastFlush = 0, rateT = 0; int rateN = 0;
                double nextTick = 0;
                while (running)
                {
                    double t = sw.Elapsed.TotalSeconds;
                    if (t < nextTick) { Thread.Sleep(1); continue; }
                    nextTick = t + 0.004;   // ~250 Hz
                    lock (gate)
                    {
                        if (Mode == "simulate") sim.Step(A, t);
                        else
                        {
                            vr.ReadPoses();
                            foreach (DeviceState s in new List<DeviceState>(A.Devices.Values)) FeedLive(s.Info.Index, t);
                        }
                        if (t - lastFlush > 0.02) { A.Flush(t); lastFlush = t; }
                    }
                    rateN++;
                    if (t - rateT >= 1.0) { SampleRate = rateN / (t - rateT); rateN = 0; rateT = t; }
                    if (Mode != "simulate" && t - lastRefresh > 1.0) { lastRefresh = t; lock (gate) RefreshDevices(false); }
                }
            }
            catch (Exception ex) { if (initError.Length == 0 && !initDone.WaitOne(0)) initError = ex.Message; Error = ex.Message; initDone.Set(); }
            finally { Native.timeEndPeriod(1); if (vr != null) vr.Dispose(); }
        }

        int refreshCount;
        void RefreshDevices(bool full)
        {
            refreshCount++;
            bool props = full || refreshCount % 5 == 0;
            for (uint i = 0; i < OpenVRSystem.MaxDevices; i++)
            {
                int cls = vr.DeviceClass(i);
                if (cls == 0) { if (A.Devices.ContainsKey((int)i)) A.RemoveDevice((int)i); continue; }
                DeviceState s; A.Devices.TryGetValue((int)i, out s);
                DeviceInfo info = s != null ? s.Info : null;
                if (info == null || info.Class != cls)
                {
                    info = new DeviceInfo(); info.Index = (int)i; info.Class = cls;
                    info.TrackingSystem = vr.GetString(i, OpenVRSystem.Prop_TrackingSystemName);
                    info.Model = vr.GetString(i, OpenVRSystem.Prop_ModelNumber);
                    info.Serial = vr.GetString(i, OpenVRSystem.Prop_SerialNumber);
                    info.Manufacturer = vr.GetString(i, OpenVRSystem.Prop_ManufacturerName);
                    info.Wireless = vr.GetBool(i, OpenVRSystem.Prop_DeviceIsWireless);
                    A.SetDevice(info);
                    props = true;
                }
                if (props)
                {
                    info.ControllerType = vr.GetString(i, OpenVRSystem.Prop_ControllerType);
                    int role = vr.Role(i);
                    info.Role = role == 1 ? "left" : role == 2 ? "right" : "";
                    info.Battery = vr.GetBool(i, OpenVRSystem.Prop_DeviceProvidesBatteryStatus) ? vr.GetFloat(i, OpenVRSystem.Prop_DeviceBatteryPercentage, -1f) : -1f;
                    info.Charging = vr.GetBool(i, OpenVRSystem.Prop_DeviceIsCharging);
                    info.Kind = cls == 1 ? "Headset" : cls == 2 ? "Controller" : cls == 3 ? "Tracker" : cls == 4 ? "Base station" : "Other";
                    info.Name = NameFor(info);
                }
            }
        }

        string NameFor(DeviceInfo i)
        {
            string tail = i.Serial.Length > 4 ? i.Serial.Substring(i.Serial.Length - 4) : i.Serial;
            if (i.Class == 1) return "Headset (" + (i.Model.Length > 0 ? i.Model : "HMD") + ")";
            if (i.Class == 2) return (i.Role == "left" ? "Left controller" : i.Role == "right" ? "Right controller" : "Controller " + tail);
            if (i.Class == 3)
            {
                string ct = i.ControllerType ?? "";
                string r = ct.StartsWith("vive_tracker_") ? ct.Substring(13).Replace('_', ' ') : "";
                return "Tracker " + (r.Length > 0 && r != "handed" ? r + " " : "") + "(" + tail + ")";
            }
            if (i.Class == 4) return "Base station " + tail;
            return "Device " + i.Index;
        }

        void FeedLive(int idx, double t)
        {
            int o = idx * OpenVRSystem.PoseSize; byte[] b = vr.PoseBytes;
            float[] m = new float[12];
            for (int k = 0; k < 12; k++) m[k] = BitConverter.ToSingle(b, o + k * 4);
            double[] p = new double[] { m[3], m[7], m[11] };
            double[] v = new double[] { BitConverter.ToSingle(b, o + 48), BitConverter.ToSingle(b, o + 52), BitConverter.ToSingle(b, o + 56) };
            double[] w = new double[] { BitConverter.ToSingle(b, o + 60), BitConverter.ToSingle(b, o + 64), BitConverter.ToSingle(b, o + 68) };
            int result = BitConverter.ToInt32(b, o + 72);
            bool valid = b[o + 76] != 0, conn = b[o + 77] != 0;
            long hash = 1469598103934665603L;
            for (int k = 0; k < 48; k++) { hash ^= b[o + k]; hash *= 1099511628211L; }
            A.Feed(idx, t, p, Quat(m), v, w, result, valid, conn, hash);
        }

        static double[] Quat(float[] m)
        {
            double r00 = m[0], r01 = m[1], r02 = m[2], r10 = m[4], r11 = m[5], r12 = m[6], r20 = m[8], r21 = m[9], r22 = m[10];
            double tr = r00 + r11 + r22, x, y, z, w;
            if (tr > 0) { double s = Math.Sqrt(tr + 1.0) * 2; w = 0.25 * s; x = (r21 - r12) / s; y = (r02 - r20) / s; z = (r10 - r01) / s; }
            else if (r00 > r11 && r00 > r22) { double s = Math.Sqrt(1.0 + r00 - r11 - r22) * 2; w = (r21 - r12) / s; x = 0.25 * s; y = (r01 + r10) / s; z = (r02 + r20) / s; }
            else if (r11 > r22) { double s = Math.Sqrt(1.0 + r11 - r00 - r22) * 2; w = (r02 - r20) / s; x = (r01 + r10) / s; y = 0.25 * s; z = (r12 + r21) / s; }
            else { double s = Math.Sqrt(1.0 + r22 - r00 - r11) * 2; w = (r10 - r01) / s; x = (r02 + r20) / s; y = (r12 + r21) / s; z = 0.25 * s; }
            return new double[] { x, y, z, w };
        }

        // Run f on the analyzer while the sampler is paused (used by the Start VR app; keep f short).
        public T Read<T>(Func<Analyzer, T> f) { lock (gate) return f(A); }
        public double Uptime { get { return sw.Elapsed.TotalSeconds; } }

        public string Status()
        {
            lock (gate)
            {
                return "{\"mode\":" + J.Str(Mode) + ",\"error\":" + J.Str(Error) + ",\"rate\":" + J.Num(SampleRate) +
                       ",\"uptime\":" + J.Num(sw.Elapsed.TotalSeconds) + ",\"lastFault\":" + J.Str(sim != null ? sim.LastFault : "") +
                       ",\"state\":" + A.StateJson(150, true) + "}";
            }
        }

        public string ReportJson()
        {
            lock (gate)
            {
                StringBuilder sb = new StringBuilder();
                sb.Append("{\"tool\":\"Start VR - Debug VR\",\"mode\":").Append(J.Str(Mode))
                  .Append(",\"started\":").Append(J.Str(Started.ToString("yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture)))
                  .Append(",\"durationSec\":").Append(J.Num(sw.Elapsed.TotalSeconds)).Append(",\"sampleRate\":").Append(J.Num(SampleRate))
                  .Append(",\"thresholds\":{\"jumpCm\":").Append(J.Num(A.JumpCm)).Append(",\"freezeSec\":").Append(J.Num(A.FreezeSec)).Append(",\"groupSec\":").Append(J.Num(A.GroupSec)).Append('}')
                  .Append(",\"software\":").Append(SoftwareJson)
                  .Append(",\"state\":").Append(A.StateJson(3000, false)).Append('}');
                return sb.ToString();
            }
        }

        // One report file per session, overwritten on every save (auto-save + button).
        public string ReportPath = "";
        public volatile bool QuitRequested;
        public string SaveReport()
        {
            if (string.IsNullOrEmpty(ReportDir)) return "";
            Directory.CreateDirectory(ReportDir);
            if (ReportPath.Length == 0)
                ReportPath = Path.Combine(ReportDir, "debug-report-" + Started.ToString("yyyy-MM-dd_HH-mm-ss", CultureInfo.InvariantCulture) + ".json");
            string tmp = ReportPath + ".tmp";
            File.WriteAllText(tmp, ReportJson(), new UTF8Encoding(false));
            if (File.Exists(ReportPath)) File.Delete(ReportPath);
            File.Move(tmp, ReportPath);
            return ReportPath;
        }

        public void Command(string cmd, string arg)
        {
            lock (gate)
            {
                double t = sw.Elapsed.TotalSeconds;
                if (cmd == "mark") A.Mark(t);
                else if (cmd == "reset") A.Reset();
                else if (cmd == "test")
                {
                    string[] parts = (arg ?? "").Split(':');
                    double secs = 30; if (parts.Length > 1) double.TryParse(parts[1], NumberStyles.Float, CultureInfo.InvariantCulture, out secs);
                    string name = parts[0];
                    if (name == "still" || name == "ir" || name == "walk") A.StartTest(name, Math.Max(5, Math.Min(300, secs)), t);
                }
                else if (cmd == "stoptest") A.StopTest(t);
            }
        }

        void ServeLoop()
        {
            while (running)
            {
                TcpClient c = null;
                try { c = listener.AcceptTcpClient(); }
                catch { if (!running) return; continue; }
                try { Handle(c); } catch { }
                finally { try { c.Close(); } catch { } }
            }
        }

        void Handle(TcpClient c)
        {
            c.ReceiveTimeout = 3000; c.SendTimeout = 3000;
            NetworkStream ns = c.GetStream();
            StreamReader rd = new StreamReader(ns, Encoding.ASCII);
            string line = rd.ReadLine();
            if (line == null) return;
            string h; while ((h = rd.ReadLine()) != null && h.Length > 0) { }
            string[] parts = line.Split(' ');
            if (parts.Length < 2) return;
            string path = parts[1], query = "";
            int qi = path.IndexOf('?'); if (qi >= 0) { query = path.Substring(qi + 1); path = path.Substring(0, qi); }
            string body, type = "application/json";
            if (path == "/" || path == "/index.html") { body = Html; type = "text/html; charset=utf-8"; }
            else if (path == "/state") body = Status();
            else if (path == "/software") body = SoftwareJson;
            else if (path == "/report") body = ReportJson();
            else if (path == "/save") body = "{\"path\":" + J.Str(SaveReport()) + "}";
            else if (path == "/finish") { QuitRequested = true; body = "{\"path\":" + J.Str(SaveReport()) + "}"; }
            else if (path == "/mark" || path == "/reset" || path == "/stoptest") { Command(path.Substring(1), ""); body = "{\"ok\":true}"; }
            else if (path == "/test") { Command("test", Uri.UnescapeDataString(query.Replace("name=", ""))); body = "{\"ok\":true}"; }
            else { Write(ns, "404 Not Found", "text/plain", "not found"); return; }
            Write(ns, "200 OK", type, body);
        }

        static void Write(NetworkStream ns, string status, string type, string body)
        {
            byte[] data = Encoding.UTF8.GetBytes(body);
            string head = "HTTP/1.1 " + status + "\r\nContent-Type: " + type + "\r\nContent-Length: " + data.Length +
                          "\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n";
            byte[] hb = Encoding.ASCII.GetBytes(head);
            ns.Write(hb, 0, hb.Length); ns.Write(data, 0, data.Length); ns.Flush();
        }

        public void Stop()
        {
            running = false;
            try { if (listener != null) listener.Stop(); } catch { }
            if (sampler != null && sampler.IsAlive) sampler.Join(2000);
        }
    }
}
