using Microsoft.Win32;

namespace OPLFleetAgent.WindowsApp;

internal static class StartupRegistration
{
    private const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
    internal const string ValueName = "OPL Fleet Agent";

    public static bool IsEnabled() => IsEnabled(ValueName);

    public static bool IsEnabled(string valueName)
    {
        var executable = Environment.ProcessPath;
        if (string.IsNullOrWhiteSpace(executable))
        {
            return false;
        }
        using var key = Registry.CurrentUser.OpenSubKey(RunKey, writable: false);
        return key?.GetValue(valueName) is string value &&
            value.Contains(executable, StringComparison.OrdinalIgnoreCase);
    }

    public static void SetEnabled(bool enabled) => SetEnabled(enabled, ValueName);

    public static void SetEnabled(bool enabled, string valueName)
    {
        using var key = Registry.CurrentUser.CreateSubKey(RunKey, writable: true);
        if (enabled)
        {
            var executable = Environment.ProcessPath ??
                throw new InvalidOperationException("The executable path is unavailable.");
            key.SetValue(valueName, Command(executable), RegistryValueKind.String);
        }
        else
        {
            key.DeleteValue(valueName, throwOnMissingValue: false);
        }
    }

    private static string Command(string executable) => $"\"{executable}\" --background";
}
