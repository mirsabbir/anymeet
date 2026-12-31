using System.Drawing.Drawing2D;

namespace AnyMeet;

/// <summary>
/// Notification-area (system tray) app. Left click starts or stops a recording;
/// right click opens the menu. After a recording stops, the transcriber runs on
/// the meeting folder unless turned off in Settings. Same behavior as macOS.
/// </summary>
sealed class TrayApp : ApplicationContext
{
    enum State { Idle, Starting, Recording, Stopping }

    readonly NotifyIcon tray = new() { Visible = true };
    readonly MeetingCapture capture = new();
    readonly System.Windows.Forms.Timer ticker = new() { Interval = 1000 };
    readonly Icon idleIcon = Dot(Color.FromArgb(0x16, 0x18, 0x1D), ring: true);
    readonly Icon recordingIcon = Dot(Color.FromArgb(0xE5, 0x48, 0x4D), ring: false);
    readonly Icon problemIcon = Warning(Color.FromArgb(0xF5, 0x9E, 0x0B));
    readonly Icon busyIcon = Dot(Color.FromArgb(0x43, 0x38, 0xCA), ring: true);
    State state_ = State.Idle;
    DateTime startedAt;
    string? folder;
    bool liveRun;  // the transcription mode captured when this recording started
    string lastMessage_ = "Ready";
    List<string> problems = new();  // what isn't being recorded right now
    string loss = "";  // what the last recording misses; stays in front of every later message until the next one starts

    /// <summary>Set at startup so the Meetings window can start and stop recordings too.</summary>
    public static TrayApp? Current { get; private set; }

    // Every change is pushed to open windows, which show the record bar.
    State state { get => state_; set { state_ = value; WebWindow.Emit("recordingChanged"); } }
    string lastMessage { get => lastMessage_; set { lastMessage_ = value; WebWindow.Emit("recordingChanged"); } }

    public bool IsIdle => state == State.Idle;

    /// <summary>The folder being recorded into, or null.</summary>
    public string? RecordingFolder => state == State.Idle ? null : folder;

    /// <summary>The Recording shape in ui/src/types.ts.</summary>
    public object Recording => new
    {
        state = state.ToString().ToLowerInvariant(),
        startedAt = state == State.Recording ? startedAt.ToUniversalTime().ToString("o") : null,
        message = lastMessage,
    };

    public TrayApp()
    {
        Current = this;
        // Created first so SynchronizationContext.Current is the UI thread's for the runner.
        tray.MouseClick += (_, e) => { if (e.Button == MouseButtons.Left) Toggle(); };
        tray.ContextMenuStrip = new ContextMenuStrip();
        tray.ContextMenuStrip.Opening += (_, _) => BuildMenu();
        ticker.Tick += (_, _) => Tick();
        TranscriptionRunner.MeetingsChanged += () => { Render(); WebWindow.Emit("meetingsChanged"); };
        Render();
        CloudJobs.AtLaunch();
    }

    async void Toggle()
    {
        if (state == State.Idle) await StartAsync();
        else if (state == State.Recording) await StopAsync();
    }

    public async Task StartAsync()
    {
        if (state != State.Idle) return;  // the tray and the window can both ask
        folder = null;
        state = State.Starting;
        Render();
        try
        {
            var live = Preferences.TranscribeMode == "live";
            var meeting = folder = MeetingStore.NewFolder(Preferences.MeetingsRoot, DateTime.Now);
            await Task.Run(() => capture.Start(meeting, live));
            loss = "";
            startedAt = DateTime.Now;
            state = State.Recording;
            lastMessage = "Recording";
            ticker.Start();
            liveRun = live && TranscriptionRunner.Start(meeting, live: true, completion: ok => TranscriptFinished(ok, meeting));
            if (live && !liveRun) lastMessage = "Recording · ⚠️ Can't transcribe live (is uv installed?)";
        }
        catch (Exception e)
        {
            await capture.StopAsync();
            if (folder != null && !Directory.EnumerateFileSystemEntries(folder).Any()) { Directory.Delete(folder); folder = null; }
            state = State.Idle;
            lastMessage = $"⚠️ Couldn't start: {e.Message}";
            tray.ShowBalloonTip(5000, "Couldn't start recording", e.Message, ToolTipIcon.Error);
        }
        Render();
    }

    /// <summary>Every second while recording: the timer, and a warning as soon as something isn't being recorded.</summary>
    void Tick()
    {
        var now = capture.Problems();
        if (now.Count > 0)
        {
            var warning = $"⚠️ Problem: {string.Join("; ", now)}. Stop and start again.";
            if (lastMessage != warning) lastMessage = warning;
            if (now.Count > problems.Count)
            {
                tray.ShowBalloonTip(10_000, "Recording problem", warning, ToolTipIcon.Warning);
                WebWindow.ShowMeetings();  // Windows can keep the tray icon out of sight
            }
        }
        else if (problems.Count > 0) lastMessage = "Recording";
        problems = now;
        Render();
    }

    /// <summary>
    /// Stops recording. In live mode the transcriber is already running and is told the
    /// recording is over; in "after" mode it starts now; `transcribe: false` skips that.
    /// </summary>
    public async Task StopAsync(bool transcribe = true)
    {
        if (state != State.Recording) return;
        state = State.Stopping;
        ticker.Stop();
        Render();
        var missing = await capture.StopAsync();
        problems = new();
        loss = missing.Count > 0 ? "⚠️ " + string.Join("; ", missing) : "";
        state = State.Idle;
        var name = Path.GetFileName(folder!);
        TranscriptionRunner.RaiseMeetingsChanged();
        lastMessage = loss != "" ? loss : $"Saved {name}";
        if (loss != "") tray.ShowBalloonTip(10_000, "Recording problem", loss, ToolTipIcon.Warning);
        if (liveRun)
        {
            File.Create(Path.Combine(folder!, "live", "done")).Dispose();  // files are closed: the live run can finish
            liveRun = false;
            Say("Finishing the live transcript");
        }
        else if (transcribe && Preferences.TranscribeMode == "after")
        {
            var meeting = folder!;
            var started = TranscriptionRunner.Start(meeting, completion: ok => TranscriptFinished(ok, meeting));
            Say(started ? $"Transcribing {name}" : "⚠️ Couldn't start the transcriber (is uv installed?)");
        }
        else if (transcribe)
        {
            CloudJobs.AfterTranscript(folder!);  // transcription is off: nothing to wait for before the backup
        }
        Render();
    }

    void TranscriptFinished(bool ok, string meeting)
    {
        var name = Path.GetFileName(meeting);
        Say(ok ? $"Transcript ready: {name}" : "⚠️ Transcription problem, see the meeting page");
        tray.ShowBalloonTip(5000, ok ? "Transcript ready" : "Transcription problem", name, ok ? ToolTipIcon.Info : ToolTipIcon.Warning);
        Render();
    }

    void Say(string text) => lastMessage = loss != "" ? $"{loss} · {text}" : text;

    void Render()
    {
        tray.Icon = state switch
        {
            State.Recording => problems.Count > 0 ? problemIcon : recordingIcon,
            State.Idle when !TranscriptionRunner.AnyRunning => idleIcon,
            _ => busyIcon,
        };
        var text = state == State.Recording && problems.Count == 0 ? $"Recording {Clock(DateTime.Now - startedAt)} · click to stop" : $"AnyMeet · {lastMessage}";
        tray.Text = text.Length > 127 ? text[..127] : text;  // Windows limit
    }

    void BuildMenu()
    {
        var menu = tray.ContextMenuStrip!;
        menu.Items.Clear();
        menu.Items.Add(new ToolStripMenuItem(lastMessage) { Enabled = false });
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(state == State.Recording ? "Stop Recording" : "Start Recording", null, (_, _) => Toggle());
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add("Open AnyMeet", null, (_, _) => WebWindow.ShowMeetings(folder != null ? Path.GetFileName(folder) : null));
        menu.Items.Add("Settings…", null, (_, _) => WebWindow.ShowSettings());
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add("Quit AnyMeet", null, async (_, _) =>
        {
            if (!CloudJobs.ConfirmQuit()) return;  // a backup or download is running and the user kept it
            if (state == State.Recording) await StopAsync(transcribe: false);
            tray.Visible = false;
            ExitThread();
        });
    }

    /// <summary>A 32×32 tray icon: a filled dot, or a ring with a dot (idle).</summary>
    static Icon Dot(Color color, bool ring)
    {
        using var bitmap = new Bitmap(32, 32);
        using (var g = Graphics.FromImage(bitmap))
        {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            using var brush = new SolidBrush(color);
            if (ring)
            {
                using var pen = new Pen(color, 3);
                g.DrawEllipse(pen, 3, 3, 26, 26);
                g.FillEllipse(brush, 10, 10, 12, 12);
            }
            else
            {
                g.FillEllipse(brush, 2, 2, 28, 28);
                g.FillRectangle(Brushes.White, 11, 11, 10, 10);  // stop square
            }
        }
        return Icon.FromHandle(bitmap.GetHicon());
    }

    /// <summary>A 32×32 tray icon: a triangle with an exclamation mark.</summary>
    static Icon Warning(Color color)
    {
        using var bitmap = new Bitmap(32, 32);
        using (var g = Graphics.FromImage(bitmap))
        {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            using var brush = new SolidBrush(color);
            g.FillPolygon(brush, new[] { new Point(16, 1), new Point(31, 30), new Point(1, 30) });
            g.FillRectangle(Brushes.Black, 14, 10, 4, 11);
            g.FillRectangle(Brushes.Black, 14, 23, 4, 4);
        }
        return Icon.FromHandle(bitmap.GetHicon());
    }

    public static string Clock(TimeSpan t) => t.TotalHours >= 1 ? $"{(int)t.TotalHours}:{t.Minutes:00}:{t.Seconds:00}" : $"{t.Minutes:00}:{t.Seconds:00}";

    protected override void Dispose(bool disposing)
    {
        if (disposing) { tray.Dispose(); ticker.Dispose(); }
        base.Dispose(disposing);
    }
}
