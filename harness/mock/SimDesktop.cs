// Simulated desktop application for the RDTE harness.
//
// A single WinForms window that plays the role of a *client-like* window
// containing nested, named session content: an application grid, an input
// field, an action button and a status line. It exists to test whether
// session-like nested content is visible through the UI Automation tree
// of a containing window. It is a simulation and is labelled as one in its
// title bar and banner; it is not, and does not imitate the behaviour of,
// any real remote-desktop or VDI product.
using System;
using System.Drawing;
using System.Windows.Forms;

public class SimDesktop : Form
{
    private TextBox input;
    private Label status;
    private string selected = "";

    public SimDesktop()
    {
        Text = "SIMULATED Desktop - SIMULATED";
        Width = 900;
        Height = 620;
        StartPosition = FormStartPosition.Manual;
        Location = new Point(60, 60);

        var banner = new Label();
        banner.Text = "SIMULATED - NOT A REAL REMOTE SESSION";
        banner.Dock = DockStyle.Top;
        banner.Height = 40;
        banner.Font = new Font("Segoe UI", 14, FontStyle.Bold);
        banner.TextAlign = ContentAlignment.MiddleCenter;
        banner.Name = "SimBanner";
        banner.AccessibleName = "SIMULATED banner";
        banner.TabStop = false;

        var grid = new FlowLayoutPanel();
        grid.Dock = DockStyle.Top;
        grid.Height = 120;
        grid.Name = "AppGrid";
        grid.AccessibleName = "Simulated application grid";

        string[] apps = new string[] {
            "Mail (simulated)", "Files (simulated)",
            "Browser (simulated)", "Reports (simulated)"
        };
        for (int i = 0; i < apps.Length; i++)
        {
            var b = new Button();
            b.Text = apps[i];
            b.Width = 190;
            b.Height = 60;
            b.TabIndex = i;
            b.Name = "AppButton" + i;
            b.AccessibleName = apps[i];
            string captured = apps[i];
            b.Click += delegate {
                selected = captured;
                status.Text = "Selected: " + captured;
            };
            grid.Controls.Add(b);
        }

        input = new TextBox();
        input.Top = 190;
        input.Left = 20;
        input.Width = 420;
        input.Name = "SimInput";
        input.AccessibleName = "Simulated input field";
        input.TabIndex = 4;

        var launch = new Button();
        launch.Text = "Open";
        launch.Top = 225;
        launch.Left = 20;
        launch.Width = 120;
        launch.Name = "LaunchButton";
        launch.AccessibleName = "Open button";
        launch.TabIndex = 5;
        launch.Click += delegate {
            string t = input.Text.Length > 0 ? input.Text : selected;
            status.Text = "Opened: " + t;
        };

        status = new Label();
        status.Top = 270;
        status.Left = 20;
        status.Width = 720;
        status.Height = 30;
        status.Name = "StatusLabel";
        status.AccessibleName = "Status";
        status.Text = "Ready";
        status.TabStop = false;

        Controls.Add(status);
        Controls.Add(launch);
        Controls.Add(input);
        Controls.Add(grid);
        Controls.Add(banner);
    }

    [STAThread]
    public static void Main()
    {
        Application.EnableVisualStyles();
        Application.Run(new SimDesktop());
    }
}
