using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

public static class AntigravityAppConsole
{
    public static Process Start(ProcessStartInfo info)
    {
        info.RedirectStandardOutput = true;
        info.RedirectStandardError = true;
        info.StandardOutputEncoding = Encoding.UTF8;
        info.StandardErrorEncoding = Encoding.UTF8;

        int wslNoticePrinted = 0;
        Action reportWslUnavailable = delegate
        {
            if (Interlocked.Exchange(ref wslNoticePrinted, 1) == 0)
                Console.WriteLine("[APP] WSL is not installed. Antigravity is using the local Windows environment.");
        };
        var output = new Channel(Console.Out, reportWslUnavailable);
        var error = new Channel(Console.Error, reportWslUnavailable);
        var app = new Process { StartInfo = info };
        app.OutputDataReceived += output.OnLine;
        app.ErrorDataReceived += error.OnLine;
        try
        {
            app.Start();
            app.BeginOutputReadLine();
            app.BeginErrorReadLine();
            return app;
        }
        catch
        {
            app.Dispose();
            throw;
        }
    }

    private sealed class Channel
    {
        private static readonly Regex LogPrefix = new Regex(@"^\d{2}:\d{2}:\d{2}\.\d{3} > ");
        private const string WslProbe = "wsl:get-state failed: Error: wsl.exe --list --verbose failed:";
        private readonly List<string> pending = new List<string>();
        private readonly TextWriter writer;
        private readonly Action reportWslUnavailable;

        public Channel(TextWriter writer, Action reportWslUnavailable)
        {
            this.writer = writer;
            this.reportWslUnavailable = reportWslUnavailable;
        }

        public void OnLine(object sender, DataReceivedEventArgs e)
        {
            string line = e.Data;
            Match prefix = line == null ? Match.Empty : LogPrefix.Match(line);
            if (line == null || prefix.Success)
                Flush();
            if (line == null)
                return;

            if (pending.Count == 0 && !line.Substring(prefix.Length).StartsWith(WslProbe, StringComparison.Ordinal))
            {
                writer.WriteLine(line);
                return;
            }

            pending.Add(line);
            if (pending.Count >= 24 ||
                line.TrimStart().StartsWith("at async Session.<anonymous> (node:electron/", StringComparison.Ordinal))
                Flush();
        }

        private void Flush()
        {
            if (pending.Count == 0)
                return;

            string message = string.Join("\n", pending).Replace("\0", "");
            // Antigravity's file logger already preserves the complete native diagnostic.
            if (message.Contains("未安装适用于 Linux 的 Windows 子系统") ||
                message.IndexOf("Windows Subsystem for Linux is not installed", StringComparison.OrdinalIgnoreCase) >= 0 ||
                message.IndexOf("Windows Subsystem for Linux is not enabled", StringComparison.OrdinalIgnoreCase) >= 0 ||
                message.IndexOf("Windows Subsystem for Linux has not been installed", StringComparison.OrdinalIgnoreCase) >= 0)
                reportWslUnavailable();
            else
                foreach (string line in pending) writer.WriteLine(line);
            pending.Clear();
        }
    }
}
