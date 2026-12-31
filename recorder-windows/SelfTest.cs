using System.Diagnostics;
using System.Reflection;
using System.Runtime.InteropServices;
using NAudio.CoreAudioApi;
using NAudio.CoreAudioApi.Interfaces;
using NAudio.Wave;

namespace AnyMeet;

/// <summary>
/// `AnyMeet.exe --self-test report.txt`: checks what keeps a recording safe and needs no screen or sound
/// device, so it runs in GitHub Actions: every Start gets its own folder, and AudioTrack with a made-up
/// device. Writes a line per check and exits 0 (all passed) or 1. Works in a temporary folder.
/// </summary>
static class SelfTest
{
    public static int Run(string report)
    {
        var lines = new List<string>();
        void Check(string name, bool ok, string detail = "") => lines.Add($"{(ok ? "PASS" : "FAIL")}  {name}{(detail == "" ? "" : $"  [{detail}]")}");
        var root = Directory.CreateTempSubdirectory("anymeet-selftest-").FullName;
        try
        {
            Folders(root, Check);
            Tracks(root, Check);
        }
        catch (Exception e) { Check("no crash", false, e.ToString()); }
        lines.Add($"{lines.Count(l => l.StartsWith("PASS"))} passed, {lines.Count(l => l.StartsWith("FAIL"))} failed");
        File.WriteAllLines(report, lines);
        Directory.Delete(root, recursive: true);
        return lines.Any(l => l.StartsWith("FAIL")) ? 1 : 0;
    }

    static void Folders(string root, Action<string, bool, string> check)
    {
        var now = new DateTime(2026, 12, 31, 14, 4, 38);
        var first = MeetingStore.NewFolder(root, now);
        File.WriteAllText(Path.Combine(first, "mic.wav"), "the first recording");
        var second = MeetingStore.NewFolder(root, now.AddSeconds(13));
        var third = MeetingStore.NewFolder(root, now.AddSeconds(20));
        var names = string.Join(", ", new[] { first, second, third }.Select(f => Path.GetFileName(f)));
        check("same minute: every recording has its own folder", names == "2026-12-31_1404, 2026-12-31_1404_2, 2026-12-31_1404_3", names);
        check("same minute: the new folders are empty", Directory.GetFiles(second).Length + Directory.GetFiles(third).Length == 0, "");
        foreach (var id in new[] { "2026-12-31_1404", "2026-12-31_1404_2", "2026-12-31_1404_12" })
        {
            var started = MeetingStore.StartedAt(id, root);
            check($"started at: {id}", started == new DateTime(2026, 12, 31, 14, 4, 0), started.ToString("s"));
        }
        check("started at: a folder with another name uses its creation date", MeetingStore.StartedAt("Team lunch", root).Date == DateTime.Now.Date, "");
    }

    static void Tracks(string root, Action<string, bool, string> check)
    {
        // A microphone that works.
        var folder = Directory.CreateDirectory(Path.Combine(root, "normal")).FullName;
        var device = new FakeDevice();
        var track = new AudioTrack(false, folder, "mic", false, device.Open(false));
        track.Start();
        Thread.Sleep(7000);
        check("microphone: no warning while it works", track.Problem == null, track.Problem ?? "");
        var cut = Path.Combine(root, "cut.wav");
        using (var from = new FileStream(Path.Combine(folder, "mic.wav"), FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
        using (var to = File.Create(cut)) from.CopyTo(to);  // what a crash would leave behind
        check("microphone: a file that was never closed keeps its audio", Seconds(cut) > 5, $"{Seconds(cut):0.0} of 7 s");
        var problem = track.Stop();
        check("microphone: 7 s make a 7 s file", problem == null && Math.Abs(Seconds(folder) - 7) < 0.5, $"{Seconds(folder):0.0} s {problem}");

        // A microphone that stops sending, without an error.
        folder = Directory.CreateDirectory(Path.Combine(root, "silent")).FullName;
        device = new FakeDevice();
        track = new AudioTrack(false, folder, "mic", false, device.Open(false));
        track.Start();
        Thread.Sleep(2000);
        device.Now = FakeDevice.State.Silent;
        Shown(track, "microphone sends nothing more", check);
        Thread.Sleep(3000);
        problem = track.Stop();
        check("microphone sends nothing more: after Stop it says what is missing", problem?.Contains("microphone: only 00:0") == true, problem ?? "nothing");

        // A microphone that is unplugged: Windows ends the capture with an error.
        folder = Directory.CreateDirectory(Path.Combine(root, "unplugged")).FullName;
        device = new FakeDevice();
        track = new AudioTrack(false, folder, "mic", false, device.Open(false));
        track.Start();
        Thread.Sleep(2000);
        device.Now = FakeDevice.State.Unplugged;
        Shown(track, "microphone unplugged", check);
        track.Stop();

        // System audio sends nothing while no app plays sound: that is not a problem.
        folder = Directory.CreateDirectory(Path.Combine(root, "loopback")).FullName;
        device = new FakeDevice { Now = FakeDevice.State.Silent };
        track = new AudioTrack(true, folder, "system", false, device.Open(true));
        track.Start();
        Thread.Sleep(7000);
        check("system audio: silence is no warning", track.Problem == null, track.Problem ?? "");
        problem = track.Stop();
        check("system audio: silence is as long as the recording", problem == null && Math.Abs(Seconds(folder) - 7) < 0.5, $"{Seconds(folder):0.0} s {problem}");

        // The disk refuses more audio.
        folder = Directory.CreateDirectory(Path.Combine(root, "full")).FullName;
        device = new FakeDevice();
        track = new AudioTrack(false, folder, "mic", false, device.Open(false));
        track.Start();
        Thread.Sleep(3000);
        track.BreakForTest();
        Shown(track, "microphone file can't be written", check);
        Thread.Sleep(5000);
        try { problem = track.Stop(); } catch (Exception e) { problem = $"Stop threw {e.GetType().Name}"; }
        check("microphone file can't be written: after Stop it says what is missing", problem?.Contains("microphone: only 00:0") == true, problem ?? "nothing");
        check("microphone file can't be written: what was recorded before stays playable", Seconds(folder) > 2, $"{Seconds(folder):0.0} of 3 s");
    }

    static void Shown(AudioTrack track, string name, Action<string, bool, string> check)
    {
        var since = DateTime.Now;
        while (track.Problem == null && DateTime.Now - since < TimeSpan.FromSeconds(12)) Thread.Sleep(100);
        var took = (DateTime.Now - since).TotalSeconds;
        check($"{name}: shown within 10 s", track.Problem != null && took <= 10, $"{took:0.0} s, {track.Problem ?? "nothing shown"}");
    }

    /// <summary>Playable seconds of a file, or of the one audio file in a folder.</summary>
    static double Seconds(string path) => MeetingStore.Seconds(Directory.Exists(path) ? Directory.GetFiles(path).Single() : path);

    /// <summary>
    /// A made-up sound device underneath NAudio, so the self-test runs the app's own SoundDevice: every
    /// 10 ms a packet of a 440 Hz tone, or nothing, or the errors Windows gives once it is unplugged.
    /// NAudio can only dispose real COM objects, so the checks don't dispose their tracks.
    /// </summary>
    sealed class FakeDevice : IAudioClient
    {
        public enum State { Sending, Silent, Unplugged }
        public volatile State Now = State.Sending;
        const int Rate = 48_000, Packet = 480;
        readonly Stopwatch clock = new();
        readonly IntPtr memory = Marshal.AllocHGlobal(Packet * 4);
        long read;

        public SoundDevice Open(bool loopback) => new(new AudioClient(this), loopback);

        /// <summary>IAudioCaptureClient, which NAudio keeps internal; called by method name.</summary>
        void Capture(string method, object?[] a)
        {
            Alive();
            var due = (long)(clock.Elapsed.TotalSeconds * Rate);
            if (Now == State.Silent) read = due;
            if (method == "GetNextPacketSize") a[0] = due - read >= Packet ? Packet : 0;
            if (method == "GetBuffer")
            {
                Marshal.Copy(Enumerable.Range(0, Packet).Select(i => 0.3f * MathF.Sin(2 * MathF.PI * 440 * i / Rate)).ToArray(), 0, memory, Packet);
                (a[0], a[1], a[2], a[3], a[4]) = (memory, Packet, AudioClientBufferFlags.None, 0L, 0L);
            }
            if (method == "ReleaseBuffer") read += Packet;
        }

        void Alive() { if (Now == State.Unplugged) throw new COMException("the device is gone", unchecked((int)0x88890004)); }
        public int Start() { Alive(); clock.Start(); return 0; }
        public int Stop() { Alive(); return 0; }
        public int Reset() { Alive(); return 0; }
        public int GetMixFormat(out IntPtr format)
        {
            var mono = WaveFormat.CreateIeeeFloatWaveFormat(Rate, 1);
            Marshal.StructureToPtr(mono, format = Marshal.AllocCoTaskMem(Marshal.SizeOf(mono)), false);
            return 0;
        }
        public int GetService(Guid id, out object service) { service = Proxy.Make(Capture); return 0; }
        public int Initialize(AudioClientShareMode mode, AudioClientStreamFlags flags, long duration, long period, WaveFormat format, ref Guid session) => 0;
        public int GetBufferSize(out uint size) { size = Rate; return 0; }
        public long GetStreamLatency() => 0;
        public int GetCurrentPadding(out int padding) { padding = 0; return 0; }
        public int IsFormatSupported(AudioClientShareMode mode, WaveFormat format, IntPtr closest) => 0;
        public int GetDevicePeriod(out long normal, out long minimum) { normal = minimum = 100_000; return 0; }
        public int SetEventHandle(IntPtr handle) => 0;
    }

    public class Proxy : DispatchProxy
    {
        Action<string, object?[]> call = null!;

        public static object Make(Action<string, object?[]> call)
        {
            var type = typeof(IAudioClient).Assembly.GetType("NAudio.CoreAudioApi.Interfaces.IAudioCaptureClient")!;
            var proxy = Create(type, typeof(Proxy));
            ((Proxy)proxy).call = call;
            return proxy;
        }

        protected override object? Invoke(MethodInfo? method, object?[]? args) { call(method!.Name, args!); return 0; }
    }
}
