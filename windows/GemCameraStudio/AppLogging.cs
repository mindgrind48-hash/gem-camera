using System.Text;

namespace GemCameraStudio;

internal static class AppLogging
{
    private static readonly object Gate = new();
    private const long MaxLogBytes = 2 * 1024 * 1024;

    public static string LogDirectory =>
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "GemCameraStudio");

    public static string StartupLogPath => Path.Combine(LogDirectory, "startup.log");

    public static string SessionLogPath => Path.Combine(LogDirectory, "studio.log");

    public static void WriteInfo(string message)
    {
        WriteLine(SessionLogPath, "INFO", message);
    }

    public static void WriteError(string context, Exception exception)
    {
        string text = $"{context}: {exception}";
        WriteLine(SessionLogPath, "ERROR", text);
        WriteLine(StartupLogPath, "ERROR", text);
    }

    private static void WriteLine(string path, string level, string message)
    {
        try
        {
            lock (Gate)
            {
                Directory.CreateDirectory(LogDirectory);
                if (File.Exists(path))
                {
                    var info = new FileInfo(path);
                    if (info.Length > MaxLogBytes)
                    {
                        string backup = path + ".old";
                        File.Copy(path, backup, overwrite: true);
                        File.WriteAllText(path, string.Empty, Encoding.UTF8);
                    }
                }

                string line = $"[{DateTime.Now:O}] [{level}] {message}{Environment.NewLine}";
                File.AppendAllText(path, line, Encoding.UTF8);
            }
        }
        catch
        {
            // Logging must never crash the application.
        }
    }
}
