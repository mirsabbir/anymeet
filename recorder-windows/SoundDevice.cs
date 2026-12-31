using System.Runtime.InteropServices;
using NAudio.CoreAudioApi;
using NAudio.Wave;

namespace AnyMeet;

/// <summary>
/// Records from the default microphone, or from the default speakers (loopback). It does what NAudio's
/// WasapiCapture does, except that unplugging the device ends the recording with an error: NAudio 2.2.1
/// stops the client on its own thread outside any try, which then ends the whole app (naudio#772).
/// </summary>
sealed class SoundDevice : IWaveIn
{
    readonly AudioClient client;
    readonly bool loopback;
    readonly WaveFormat mix;
    Thread? thread;
    volatile bool stop;
    public WaveFormat WaveFormat { get; set; }
    public event EventHandler<WaveInEventArgs>? DataAvailable;
    public event EventHandler<StoppedEventArgs>? RecordingStopped;

    public SoundDevice(bool loopback)
        : this((loopback ? WasapiLoopbackCapture.GetDefaultLoopbackCaptureDevice() : WasapiCapture.GetDefaultCaptureDevice()).AudioClient, loopback) { }

    public SoundDevice(AudioClient client, bool loopback)
    {
        (this.client, this.loopback) = (client, loopback);
        mix = client.MixFormat;
        WaveFormat = mix.AsStandardWaveFormat();
    }

    public void StartRecording()
    {
        const long OneSecond = 10_000_000;  // Windows keeps this much while the disk is slow
        client.Initialize(AudioClientShareMode.Shared, loopback ? AudioClientStreamFlags.Loopback : AudioClientStreamFlags.None, OneSecond, 0, mix, Guid.Empty);
        thread = new Thread(Run) { IsBackground = true };
        thread.Start();
    }

    void Run()
    {
        Exception? error = null;
        try
        {
            client.Start();
            while (!stop)
            {
                Thread.Sleep(50);
                Poll();
            }
        }
        catch (Exception e) { error = e; }
        try { client.Stop(); } catch (Exception) { }  // fails too when the device is gone
        RecordingStopped?.Invoke(this, new StoppedEventArgs(error));
    }

    /// <summary>Passes on what has arrived, also when that is nothing: AudioTrack then fills in silence.</summary>
    void Poll()
    {
        using var audio = new MemoryStream();
        while (client.AudioCaptureClient.GetNextPacketSize() > 0)
        {
            var from = client.AudioCaptureClient.GetBuffer(out int frames, out var flags);
            var packet = new byte[frames * WaveFormat.BlockAlign];
            if ((flags & AudioClientBufferFlags.Silent) == 0) Marshal.Copy(from, packet, 0, packet.Length);
            client.AudioCaptureClient.ReleaseBuffer(frames);
            audio.Write(packet);
        }
        DataAvailable?.Invoke(this, new WaveInEventArgs(audio.ToArray(), (int)audio.Length));
    }

    public void StopRecording() => stop = true;

    public void Dispose()
    {
        stop = true;
        thread?.Join();
        client.Dispose();
    }
}
