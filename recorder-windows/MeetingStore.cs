using System.ComponentModel;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text.Json;
using NAudio.Wave;
using Windows.Storage;
using Windows.Storage.FileProperties;

namespace AnyMeet;

/// <summary>
/// Reads meeting folders under %USERPROFILE%\Meetings into the shapes the UI expects
/// (ui/src/types.ts: MeetingSummary, Meeting, MeetingFile, Segment).
/// </summary>
static class MeetingStore
{
    static readonly HashSet<string> AudioExtensions = new(StringComparer.OrdinalIgnoreCase) { ".m4a", ".mp3", ".wav", ".flac", ".aac" };

    /// <summary>Ids come from the UI: only direct children of the meetings folder are valid.</summary>
    public static string? Folder(string id)
    {
        if (string.IsNullOrEmpty(id) || id.IndexOfAny(Path.GetInvalidFileNameChars()) >= 0 || id is "." or "..") return null;
        var path = Path.Combine(Preferences.MeetingsRoot, id);
        return Directory.Exists(path) ? path : null;
    }

    /// <summary>
    /// Makes the folder for a recording that starts now. It is always a new one: a second recording
    /// in the same minute gets _2, so it can't touch the first one's files.
    /// </summary>
    public static string NewFolder(string root, DateTime now)
    {
        Directory.CreateDirectory(root);
        var name = now.ToString("yyyy-MM-dd_HHmm", CultureInfo.InvariantCulture);
        for (int n = 1; ; n++)
        {
            var folder = Path.Combine(root, n == 1 ? name : $"{name}_{n}");
            if (CreateDirectoryW(folder, IntPtr.Zero)) return folder;
            var error = Marshal.GetLastPInvokeError();
            if (error != 183) throw new Win32Exception(error);  // 183: it exists already
        }
    }

    // Directory.CreateDirectory is also happy with a folder that exists; this one says so.
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CreateDirectoryW(string path, IntPtr security);

    /// <summary>When a meeting started: the first 15 characters of its name, without the _2 of NewFolder.</summary>
    public static DateTime StartedAt(string id, string folder) =>
        DateTime.TryParseExact(id[..Math.Min(15, id.Length)], "yyyy-MM-dd_HHmm", CultureInfo.InvariantCulture, DateTimeStyles.None, out var parsed)
            ? parsed : Directory.GetCreationTime(folder);

    public static List<Dictionary<string, object?>> List()
    {
        if (!Directory.Exists(Preferences.MeetingsRoot)) return new();
        return Directory.GetDirectories(Preferences.MeetingsRoot)
            .Where(d => !Path.GetFileName(d).StartsWith('.'))
            .Select(d => Summary(Path.GetFileName(d), d))
            .OrderByDescending(m => (string)m["startedAt"]!)
            .ThenByDescending(m => (string)m["id"]!, StringComparer.Ordinal)  // started in the same minute: _2 is the newer one
            .ToList();
    }

    public static async Task<Dictionary<string, object?>?> Get(string id)
    {
        if (Folder(id) is not string folder) return null;
        var meeting = Summary(id, folder);
        var transcript = ReadTranscript(folder);
        var segments = transcript is JsonElement t && t.TryGetProperty("segments", out var s) ? s.EnumerateArray().ToList() : new();
        meeting["folder"] = folder;
        meeting["model"] = transcript is JsonElement t2 && t2.TryGetProperty("model", out var m) ? m.GetString() : null;
        meeting["segments"] = segments;
        meeting["transcriptText"] = string.Join("\n\n", segments
            .Where(x => !string.IsNullOrEmpty(x.GetProperty("text").GetString()))
            .Select(x => $"[{Clock(x.GetProperty("start").GetDouble())}] {x.GetProperty("speaker").GetString()}: {x.GetProperty("text").GetString()}"));
        meeting["files"] = await Files(folder);
        meeting["summary"] = ReadJson(folder, "summary.json");
        var log = Path.Combine(folder, "transcribe.log");
        if ((string?)meeting["status"] == "failed" && File.Exists(log))
            meeting["error"] = File.ReadLines(log).LastOrDefault(l => l.Trim().Length > 0) ?? "";  // the transcriber's own last words
        // What a running transcription is doing and how far it is (the transcriber's progress.py).
        if ((string?)meeting["status"] == "transcribing")
            meeting["progress"] = ReadJson(folder, "progress.json");  // null while being replaced: next poll
        return meeting;
    }

    static Dictionary<string, object?> Summary(string id, string folder)
    {
        var segments = ReadTranscript(folder) is JsonElement t && t.TryGetProperty("segments", out var s) ? s.EnumerateArray().ToList() : null;
        string status =
            TranscriptionRunner.IsRunning(folder) ? "transcribing" :
            segments != null ? (segments.Any(x => !string.IsNullOrEmpty(x.GetProperty("failed").GetString())) ? "failed" : "done") :
            File.Exists(Path.Combine(folder, "transcribe.log")) ? "failed" : "none";
        var preview = segments?.Select(x => x.GetProperty("text").GetString()).FirstOrDefault(x => !string.IsNullOrEmpty(x)) ?? "";
        var started = StartedAt(id, folder);
        var summary = ReadJson(folder, "summary.json");
        return new()
        {
            ["id"] = id,
            ["startedAt"] = started.ToString("yyyy-MM-dd'T'HH:mm:ss", CultureInfo.InvariantCulture),  // local time, as the folder name is
            ["durationSec"] = MediaFiles(folder).Where(IsAudio).Select(f => Probe(f)?.TotalTime.TotalSeconds ?? 0).DefaultIfEmpty(0).Max(),
            ["status"] = status,
            ["preview"] = preview.Length > 140 ? preview[..140] : preview,
            // The files here, the cloud copy, a background job and the AI summary's title (transcriber/cloud.py, job.py, summary.py).
            ["local"] = Directory.GetFiles(folder).ToDictionary(f => Path.GetFileName(f), f => new FileInfo(f).Length),
            ["cloud"] = ReadJson(folder, "cloud.json") is JsonElement c && c.TryGetProperty("files", out var files) ? files : null,
            ["job"] = ReadJson(folder, "job.json"),
            ["title"] = summary is JsonElement sj && sj.TryGetProperty("title", out var title) ? title.GetString() : null,
        };
    }

    /// <summary>
    /// A JSON file in the folder, or null when it's missing or being replaced right now. Opened so the
    /// transcriber can still replace or delete it meanwhile (os.replace fails on a file open without that).
    /// </summary>
    public static JsonElement? ReadJson(string folder, string name)
    {
        var path = Path.Combine(folder, name);
        if (!File.Exists(path)) return null;
        try
        {
            using var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            return JsonDocument.Parse(file).RootElement.Clone();
        }
        catch (Exception e) when (e is IOException or JsonException or UnauthorizedAccessException) { return null; }
    }

    static JsonElement? ReadTranscript(string folder) => ReadJson(folder, "transcript.json");

    static bool IsAudio(string path) => AudioExtensions.Contains(Path.GetExtension(path));

    /// Virtual host for the meetings folder in WebView2 (see WebWindow), so recordings play in the app.
    public const string MediaHost = "media.anymeet";
    static string MediaUrl(string path) =>
        $"https://{MediaHost}/{Uri.EscapeDataString(Path.GetFileName(Path.GetDirectoryName(path)!))}/{Uri.EscapeDataString(Path.GetFileName(path))}";

    static IEnumerable<string> MediaFiles(string folder) => Directory.GetFiles(folder).OrderBy(f => f)
        .Where(f => Path.GetFileName(f).StartsWith("display-") || IsAudio(f));

    /// <summary>Duration and format of an audio file, or null when Media Foundation can't read it.</summary>
    static (TimeSpan TotalTime, WaveFormat Format)? Probe(string path)
    {
        try
        {
            using var reader = new MediaFoundationReader(path);
            return (reader.TotalTime, reader.WaveFormat);
        }
        catch { return null; }
    }

    /// <summary>Playable seconds in an audio file; 0 when it can't be read.</summary>
    public static double Seconds(string path)
    {
        try
        {
            using WaveStream reader = path.EndsWith(".wav") ? new WaveFileReader(path) : new MediaFoundationReader(path);
            return reader.TotalTime.TotalSeconds;
        }
        catch { return 0; }
    }

    static async Task<List<Dictionary<string, object?>>> Files(string folder)
    {
        var result = new List<Dictionary<string, object?>>();
        foreach (var path in MediaFiles(folder))
        {
            var name = Path.GetFileName(path);
            if (name.StartsWith("display-"))
            {
                result.Add(new() { ["name"] = name, ["path"] = path, ["url"] = MediaUrl(path), ["kind"] = "display", ["info"] = "Video", ["thumbnail"] = await Thumbnail(path) });
                continue;
            }
            var stem = Path.GetFileNameWithoutExtension(path);
            var who = stem == "mic" ? "Me · " : stem == "system" ? "Others · " : "";
            var info = who + "Audio";
            if (Probe(path) is var (_, format))
            {
                var channels = format.Channels switch { 1 => "Mono", 2 => "Stereo", var c => $"{c} channels" };
                info = $"{who}{channels} · {format.SampleRate / 1000} kHz";
            }
            result.Add(new() { ["name"] = name, ["path"] = path, ["url"] = MediaUrl(path), ["kind"] = "audio", ["info"] = info });
        }
        return result;
    }

    /// <summary>The thumbnail Windows Explorer would show, as a data: URL.</summary>
    static async Task<string?> Thumbnail(string path)
    {
        try
        {
            var file = await StorageFile.GetFileFromPathAsync(path);
            using var thumb = await file.GetThumbnailAsync(ThumbnailMode.SingleItem, 640);
            using var memory = new MemoryStream();
            await thumb.AsStreamForRead().CopyToAsync(memory);
            return $"data:{thumb.ContentType};base64,{Convert.ToBase64String(memory.ToArray())}";
        }
        catch { return null; }
    }

    static string Clock(double seconds)
    {
        var t = TimeSpan.FromSeconds(Math.Floor(seconds));
        return $"{(int)t.TotalHours:00}:{t.Minutes:00}:{t.Seconds:00}";
    }
}
