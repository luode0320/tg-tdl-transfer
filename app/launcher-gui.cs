using System;
using System.Diagnostics;
using System.IO;
using System.Windows.Forms;

internal static class Program
{
    // [参数] 无。
    // [返回] 无。
    // 最近修改时间 2026-05-24 21:40:00 改为从根目录启动 app 目录中的 GUI 实现。
    [STAThread]
    private static void Main()
    {
        // 1. 根目录只放用户入口，实际脚本统一收纳到 app 目录。
        string root = AppDomain.CurrentDomain.BaseDirectory;
        string appRoot = Path.Combine(root, "app");
        string script = Path.Combine(appRoot, "run-gui.ps1");
        if (!File.Exists(script))
        {
            MessageBox.Show("找不到 app\\run-gui.ps1，请确认 app 目录和 exe 放在同一层。", "启动失败", MessageBoxButtons.OK, MessageBoxIcon.Error);
            return;
        }

        // 2. 优先使用系统 PowerShell，并隐藏控制台窗口，只显示 PowerShell WinForms GUI。
        string powershell = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), @"WindowsPowerShell\v1.0\powershell.exe");
        if (!File.Exists(powershell))
        {
            powershell = "powershell.exe";
        }

        ProcessStartInfo startInfo = new ProcessStartInfo();
        startInfo.FileName = powershell;
        startInfo.Arguments = "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File \"" + script + "\"";
        startInfo.WorkingDirectory = appRoot;
        startInfo.UseShellExecute = false;
        startInfo.CreateNoWindow = true;
        startInfo.WindowStyle = ProcessWindowStyle.Hidden;

        try
        {
            Process.Start(startInfo);
        }
        catch (Exception ex)
        {
            MessageBox.Show("启动图形界面失败：" + ex.Message, "启动失败", MessageBoxButtons.OK, MessageBoxIcon.Error);
        }
    }
}
