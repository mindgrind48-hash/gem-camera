using GemCameraStudio.UI;

namespace GemCameraStudio;

internal static class Program
{
    [STAThread]
    private static void Main()
    {
        AppLogging.WriteInfo($"Starting Gem Camera Studio ({Environment.OSVersion}, .NET {Environment.Version}, BaseDir={AppContext.BaseDirectory}).");

        try
        {
            ApplicationConfiguration.Initialize();
            Application.SetUnhandledExceptionMode(UnhandledExceptionMode.CatchException);
            Application.ThreadException += (_, args) => HandleFatalOrThreadException("UI thread exception", args.Exception, showDialog: true);
            AppDomain.CurrentDomain.UnhandledException += (_, args) =>
            {
                if (args.ExceptionObject is Exception ex)
                    HandleFatalOrThreadException("AppDomain unhandled exception", ex, showDialog: false);
            };
            TaskScheduler.UnobservedTaskException += (_, args) =>
            {
                AppLogging.WriteError("Unobserved task exception", args.Exception);
                args.SetObserved();
            };

            Application.Run(new GemCameraForm());
        }
        catch (Exception ex)
        {
            HandleFatalOrThreadException("Startup exception", ex, showDialog: true);
        }
    }

    private static void HandleFatalOrThreadException(string context, Exception exception, bool showDialog)
    {
        AppLogging.WriteError(context, exception);

        if (!showDialog) return;

        try
        {
            if (Thread.CurrentThread.GetApartmentState() == ApartmentState.STA)
            {
                MessageBox.Show(
                    $"Gem Camera Studio encountered an error.\n\n{exception.Message}\n\nDetails written to:\n{AppLogging.StartupLogPath}",
                    "Gem Camera Studio — Error",
                    MessageBoxButtons.OK,
                    MessageBoxIcon.Error);
            }
        }
        catch
        {
            // Never throw from the last-resort error handler.
        }
    }
}
