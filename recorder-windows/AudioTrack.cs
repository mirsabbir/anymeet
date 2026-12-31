using System.Diagnostics;
using NAudio.MediaFoundation;
using NAudio.Wave;

namespace AnyMeet;

/// <summary>
/// Records one audio source (the default microphone, or system audio through
/// WASAPI loopback) to a WAV file, then encodes it to AAC (.m4a) on stop.
/// Loopback delivers nothing while no app plays sound, so gaps are filled with
/// silence: every track stays aligned to the recording clock, which the
/// transcriber needs to put "Me" and "Others" in the right order.
/// A microphone sends audio all the time, so there a gap is a problem.
/// </summary>
sealed class AudioTrack : IDisposable
{
    /// <summary>Seconds without microphone audio, while recording or missing after Stop, that are a problem.</summary>
    const double Patience = 5;

    readonly IWaveIn capture;
    readonly bool loopback;
    readonly string label;
    readonly string wavPath;
    readonly string m4aPath;
    readonly FileStream file;
    readonly WaveFileWriter writer;
    readonly WaveFileWriter? live;  // live/<name>.wav, read while it grows by the live transcriber
    readonly Stopwatch clock = new();
    readonly object gate = new();
    long written;   // bytes in the file, silence included
    long received;  // bytes from the device
    TimeSpan lastAudio, lastFlush;
    bool stopped;
    Exception? error;

    /// <summary>`source` stands in for the device in the self-test.</summary>
    public AudioTrack(bool loopback, string folder, string name, bool liveCopy, IWaveIn? source = null)
    {
        this.loopback = loopback;
        label = loopback ? "system audio" : "microphone";
        capture = source ?? new SoundDevice(loopback);
        wavPath = Path.Combine(folder, name + ".wav");
        m4aPath = Path.Combine(folder, name + ".m4a");
        file = new FileStream(wavPath, FileMode.CreateNew, FileAccess.Write, FileShare.Read);
        writer = new WaveFileWriter(file, capture.WaveFormat);
        if (liveCopy)
        {
            Directory.CreateDirectory(Path.Combine(folder, "live"));
            live = new WaveFileWriter(Path.Combine(folder, "live", name + ".wav"), capture.WaveFormat);
        }
        capture.DataAvailable += (_, e) => Write(e.Buffer, e.BytesRecorded);
        capture.RecordingStopped += (_, e) => { error ??= e.Exception; };
    }

    /// <summary>Why this source isn't being recorded right now, or null.</summary>
    public string? Problem
    {
        get
        {
            if (error != null) return $"the {label} is not being recorded ({error.Message})";
            return !loopback && (clock.Elapsed - lastAudio).TotalSeconds > Patience ? $"the {label} is not being recorded (no audio arrives)" : null;
        }
    }

    /// <summary>Self-test: from now on the file can't be written.</summary>
    public void BreakForTest() => file.Close();

    public void Start()
    {
        clock.Start();
        capture.StartRecording();
    }

    void Write(byte[] buffer, int count)
    {
        lock (gate)
        {
            if (stopped) return;  // the device can still send a last buffer
            // This buffer ends now, so it started one buffer-length ago.
            PadSilenceTo(clock.Elapsed - TimeSpan.FromSeconds((double)count / writer.WaveFormat.AverageBytesPerSecond));
            Emit(buffer, count);
            written += count;
            received += count;
            var now = clock.Elapsed;
            if (count > 0) lastAudio = now;
            if (now - lastFlush < TimeSpan.FromSeconds(1)) return;
            writer.Flush();  // also writes the length into the header: a crash costs a second, not the whole file
            lastFlush = now;
        }
    }

    /// <summary>Writes zeros until the file is as long as <paramref name="until"/>, if it is behind by more than 100 ms.</summary>
    void PadSilenceTo(TimeSpan until)
    {
        var format = writer.WaveFormat;
        long expected = (long)(until.TotalSeconds * format.AverageBytesPerSecond);
        long missing = expected - written;
        if (missing < format.AverageBytesPerSecond / 10) return;
        missing -= missing % format.BlockAlign;
        var zeros = new byte[Math.Min(missing, format.AverageBytesPerSecond)];
        for (long left = missing; left > 0; left -= zeros.Length)
        {
            Emit(zeros, (int)Math.Min(left, zeros.Length));
        }
        written += missing;
    }

    void Emit(byte[] data, int count)
    {
        writer.Write(data, 0, count);
        if (live == null) return;
        live.Write(data, 0, count);
        live.Flush();  // so the live transcriber sees it now, not when a buffer fills
    }

    /// <summary>Stops, pads to the end of the recording and encodes to .m4a. Returns what the file misses, or null.</summary>
    public string? Stop()
    {
        var length = clock.Elapsed;
        capture.StopRecording();
        var path = wavPath;
        try
        {
            lock (gate)
            {
                stopped = true;
                if (error == null) PadSilenceTo(length);
            }
            writer.Dispose();
            live?.Dispose();
            path = Encode();
        }
        catch (Exception e) { error ??= e; }  // the WAV still has what was recorded

        // Silence was filled in for time without audio, so for the microphone count what it sent.
        var saved = Math.Min(MeetingStore.Seconds(path), loopback ? double.MaxValue : (double)received / capture.WaveFormat.AverageBytesPerSecond);
        var missing = length.TotalSeconds - saved > Math.Min(Patience, 1 + length.TotalSeconds / 2);
        if (!missing && error == null) return null;
        var what = missing ? $"only {TrayApp.Clock(TimeSpan.FromSeconds(saved))} of {TrayApp.Clock(length)} was recorded" : null;
        return $"{label}: " + string.Join(", ", new[] { what, error?.Message }.Where(x => x != null));
    }

    /// <summary>Encodes the WAV to .m4a and returns the file to keep: the WAV when that isn't possible.</summary>
    string Encode()
    {
        try
        {
            using (var reader = new WaveFileReader(wavPath))
            {
                MediaFoundationApi.Startup();
                MediaFoundationEncoder.EncodeToAac(reader.ToSampleProvider().ToWaveProvider16(), m4aPath, 128_000);
            }
            if (MeetingStore.Seconds(m4aPath) < MeetingStore.Seconds(wavPath) - 1) throw new IOException("the .m4a is too short");
            File.Delete(wavPath);
            return m4aPath;
        }
        catch (Exception)  // Windows encodes mono or stereo at 44.1 or 48 kHz only, or the disk is full
        {
            File.Delete(m4aPath);
            return wavPath;
        }
    }

    public void Dispose()
    {
        capture.Dispose();
        try { writer.Dispose(); live?.Dispose(); }
        catch (Exception e) when (e is IOException or ObjectDisposedException) { }  // the disk is full; Stop has said so
    }
}
