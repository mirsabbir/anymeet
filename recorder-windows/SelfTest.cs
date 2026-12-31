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
        finally { Directory.Delete(root, recursive: true); }
        lines.Add($"{lines.Count(l => l.StartsWith("PASS"))} passed, {lines.Count(l => l.StartsWith("FAIL"))} failed");
        File.WriteAllLines(report, lines);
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
        var track = new AudioTrack(false, folder, "mic", false, device);
        track.Start();
        Thread.Sleep(7000);
        check("microphone: no warning while it works", track.Problem == null, track.Problem ?? "");
        var cut = Path.Combine(root, "cut.wav");
        using (var from = new FileStream(Path.Combine(folder, "mic.wav"), FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
        using (var to = File.Create(cut)) from.CopyTo(to);  // what a crash would leave behind
        check("microphone: a file that was never closed keeps its audio", Seconds(cut) > 5, $"{Seconds(cut):0.0} of 7 s");
        var problem = track.Stop();
        check("microphone: 7 s make a 7 s file", problem == null && Math.Abs(Seconds(folder) - 7) < 0.5, $"{Seconds(folder):0.0} s {problem}");
        track.Dispose();

        // A microphone that stops sending, without an error.
        folder = Directory.CreateDirectory(Path.Combine(root, "silent")).FullName;
        device = new FakeDevice();
        track = new AudioTrack(false, folder, "mic", false, device);
        track.Start();
        Thread.Sleep(2000);
        device.Sending = false;
        Shown(track, "microphone sends nothing more", check);
        Thread.Sleep(3000);
        problem = track.Stop();
        check("microphone sends nothing more: after Stop it says what is missing", problem?.Contains("microphone: only 00:0") == true, problem ?? "nothing");
        track.Dispose();

        // A microphone that is unplugged: Windows ends the capture with an error.
        folder = Directory.CreateDirectory(Path.Combine(root, "unplugged")).FullName;
        device = new FakeDevice();
        track = new AudioTrack(false, folder, "mic", false, device);
        track.Start();
        Thread.Sleep(2000);
        device.Fail(new IOException("the device is gone"));
        Shown(track, "microphone unplugged", check);
        track.Stop();
        track.Dispose();

        // System audio sends nothing while no app plays sound: that is not a problem.
        folder = Directory.CreateDirectory(Path.Combine(root, "loopback")).FullName;
        device = new FakeDevice { Sending = false };
        track = new AudioTrack(true, folder, "system", false, device);
        track.Start();
        Thread.Sleep(7000);
        check("system audio: silence is no warning", track.Problem == null, track.Problem ?? "");
        problem = track.Stop();
        check("system audio: silence is as long as the recording", problem == null && Math.Abs(Seconds(folder) - 7) < 0.5, $"{Seconds(folder):0.0} s {problem}");
        track.Dispose();

        // The disk refuses more audio.
        folder = Directory.CreateDirectory(Path.Combine(root, "full")).FullName;
        device = new FakeDevice();
        track = new AudioTrack(false, folder, "mic", false, device);
        track.Start();
        Thread.Sleep(3000);
        track.BreakForTest();
        Shown(track, "microphone file can't be written", check);
        Thread.Sleep(5000);
        try { problem = track.Stop(); } catch (Exception e) { problem = $"Stop threw {e.GetType().Name}"; }
        check("microphone file can't be written: after Stop it says what is missing", problem?.Contains("microphone: only 00:0") == true, problem ?? "nothing");
        check("microphone file can't be written: what was recorded before stays playable", Seconds(folder) > 2, $"{Seconds(folder):0.0} of 3 s");
        track.Dispose();
    }

    static void Shown(AudioTrack track, string name, Action<string, bool, string> check)
    {
        var since = DateTime.Now;
        while (track.Problem == null && DateTime.Now - since < TimeSpan.FromSeconds(12)) Thread.Sleep(100);
        var took = (DateTime.Now - since).TotalSeconds;
        check($"{name}: shown within 10 s", track.Problem != null && took <= 10, $"{took:0.0} s, {track.Problem ?? "nothing shown"}");
    }

    /// <summary>Playable seconds of a file, or of the one audio file in a folder; 0 when it can't be read.</summary>
    static double Seconds(string path)
    {
        try
        {
            if (Directory.Exists(path)) path = Directory.GetFiles(path).Single();
            using WaveStream reader = path.EndsWith(".wav") ? new WaveFileReader(path) : new MediaFoundationReader(path);
            return reader.TotalTime.TotalSeconds;
        }
        catch { return 0; }
    }

    /// <summary>A sound device that sends a 440 Hz tone, 100 ms at a time.</summary>
    sealed class FakeDevice : IWaveIn
    {
        readonly System.Threading.Timer timer;
        public volatile bool Sending = true;
        public WaveFormat WaveFormat { get; set; } = WaveFormat.CreateIeeeFloatWaveFormat(48_000, 1);
        public event EventHandler<WaveInEventArgs>? DataAvailable;
        public event EventHandler<StoppedEventArgs>? RecordingStopped;

        public FakeDevice() => timer = new(_ => Send());
        public void StartRecording() => timer.Change(100, 100);
        public void StopRecording() => timer.Change(Timeout.Infinite, Timeout.Infinite);
        public void Dispose() => timer.Dispose();

        void Send()
        {
            if (!Sending) return;
            var samples = Enumerable.Range(0, 4_800).SelectMany(i => BitConverter.GetBytes(0.3f * MathF.Sin(2 * MathF.PI * 440 * i / 48_000))).ToArray();
            // Like NAudio's capture thread: an exception from the handler ends the recording.
            try { DataAvailable?.Invoke(this, new WaveInEventArgs(samples, samples.Length)); }
            catch (Exception e) { Fail(e); }
        }

        public void Fail(Exception e)
        {
            Sending = false;
            StopRecording();
            RecordingStopped?.Invoke(this, new StoppedEventArgs(e));
        }
    }
}
