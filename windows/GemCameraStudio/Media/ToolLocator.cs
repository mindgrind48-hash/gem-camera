namespace GemCameraStudio.Media;

internal static class ToolLocator
{
    public static string? FindExecutable(string fileName)
    {
        string? processDir = Path.GetDirectoryName(Environment.ProcessPath);
        if (!string.IsNullOrWhiteSpace(processDir))
        {
            string candidate = Path.Combine(processDir, fileName);
            if (File.Exists(candidate)) return candidate;
        }

        if (!string.IsNullOrWhiteSpace(AppContext.BaseDirectory))
        {
            string candidate = Path.Combine(AppContext.BaseDirectory, fileName);
            if (File.Exists(candidate)) return candidate;
        }

        string? pathEnv = Environment.GetEnvironmentVariable("PATH");
        if (!string.IsNullOrWhiteSpace(pathEnv))
        {
            foreach (string dir in pathEnv.Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries))
            {
                try
                {
                    string trimmed = dir.Trim().Trim('"');
                    if (string.IsNullOrWhiteSpace(trimmed)) continue;
                    string candidate = Path.Combine(trimmed, fileName);
                    if (File.Exists(candidate)) return candidate;
                }
                catch
                {
                    // Ignore malformed PATH segments.
                }
            }
        }

        return null;
    }
}
