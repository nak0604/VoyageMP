// VoyageMP launcher - the window.
using System;
using System.Collections.Concurrent;
using System.Drawing;
using System.IO;
using System.Threading;
using System.Windows.Forms;

namespace VoyageMP
{
    public sealed class LauncherForm : Form
    {
        [System.Runtime.InteropServices.DllImport("user32.dll")]
        static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

        readonly string launcherRoot;
        readonly Installer installer;
        readonly Updater updater;
        readonly bool afterUpdate;
        UpdateInfo update;
        bool updateBusy;
        Label updateStatus;
        Button updateBtn, backBtn;
        CheckBox updateBox;
        string gameDir;
        Relay relay;
        SaveSender sender;
        SaveReceiver receiver;
        LogSender logSender;
        LogReceiver logReceiver;
        readonly System.Text.StringBuilder launcherLog = new System.Text.StringBuilder();
        string hostCode;
        readonly ConcurrentQueue<string> logQueue = new ConcurrentQueue<string>();
        readonly ConcurrentQueue<string> controlQueue = new ConcurrentQueue<string>();
        readonly System.Windows.Forms.Timer timer = new System.Windows.Forms.Timer();
        bool clipboardCleared;

        Label gamePath, installStatus, linkStatus, saveStatus, logStatus;
        Button browseBtn, installBtn, uninstallBtn, hostBtn, joinBtn, stopBtn, copyBtn, playBtn, acceptBtn, declineBtn;
        Button checklistBtn, collectLogsBtn, sendLogsBtn, acceptLogsBtn, declineLogsBtn;
        RadioButton hostRadio, joinRadio;
        ComboBox saveCombo;
        TextBox codeBox, logBox;
        CheckBox noCefBox;
        Panel hostPanel, joinPanel, offerPanel, logOfferPanel;

        public LauncherForm(string launcherRoot) : this(launcherRoot, false) { }

        public LauncherForm(string launcherRoot, bool afterUpdate)
        {
            this.launcherRoot = launcherRoot;
            this.afterUpdate = afterUpdate;
            updater = Updater.Create(launcherRoot);
            installer = new Installer(launcherRoot);
            Text = "VoyageMP " + installer.PayloadVersion;
            StartPosition = FormStartPosition.CenterScreen;
            // Started from a hidden PowerShell, Windows opens the window behind whatever has focus: bring it forward
            // once (a brief TopMost flip is the standard way that Windows allows).
            // The launcher is started with a hidden window (so no console shows), and Windows applies that to the
            // first window the process shows; showing it again explicitly is honoured.
            Shown += delegate { ShowWindow(Handle, 1 /* SW_SHOWNORMAL */); TopMost = true; Activate(); BringToFront(); TopMost = false; };
            AutoScaleMode = AutoScaleMode.Dpi;
            Font = new Font("Segoe UI", 9.5f);
            ClientSize = new Size(620, 820);
            MinimumSize = new Size(560, 640);
            FormBorderStyle = FormBorderStyle.Sizable;
            BuildUi();
            timer.Interval = 50;
            timer.Tick += (s, e) => OnTick();
            timer.Start();
            FormClosing += (s, e) => StopRelay();
            gameDir = Game.Find();
            LogArchive.Start();
            Log("[launcher] VoyageMP " + installer.PayloadVersion + " started");
            SnapshotGameLogs("found from an earlier game session");
            RefreshGame();
            Shown += delegate
            {
                if (afterUpdate && Game.LooksLikeGame(gameDir) && Installer.InstalledVersion(gameDir) != null) DoInstall();
                else if (updater != null && Settings.CheckForUpdates) CheckForUpdates(false);
            };
        }

        // ---------------------------------------------------------------- updates
        void CheckForUpdates(bool asked)
        {
            if (updater == null || updateBusy) return;
            updateBusy = true;
            updateStatus.Text = "Checking for updates...";
            RefreshUpdate();
            ThreadPool.QueueUserWorkItem(_ =>
            {
                UpdateInfo u = null;
                string err = null;
                try { u = updater.Check(); } catch (Exception e) { err = e.Message; }
                try
                {
                    BeginInvoke((Action)(() =>
                    {
                        updateBusy = false;
                        update = u;
                        if (err != null) { updateStatus.Text = "Could not check for updates"; Log("[update] could not check: " + err); if (asked) MessageBox.Show(this, "Could not check for updates: " + err, "VoyageMP"); }
                        else updateStatus.Text = u != null ? "VoyageMP " + u.Version + " is available" : "You have the newest version";
                        RefreshUpdate();
                    }));
                }
                catch (InvalidOperationException) { }    // the window was closed meanwhile
            });
        }

        void RefreshUpdate()
        {
            updateBtn.Text = update != null ? "Update" : "Check now";
            updateBtn.Enabled = updater != null && !updateBusy && relay == null;
            string prev = updater == null ? null : updater.PreviousVersion;
            backBtn.Visible = prev != null;
            backBtn.Text = "Back to " + prev;
            backBtn.Enabled = !updateBusy && relay == null;
        }

        void UpdateClicked()
        {
            if (update == null) { CheckForUpdates(true); return; }
            if (Saves.GameRunning()) { MessageBox.Show(this, "Close the game first.", "VoyageMP"); return; }
            var u = update;
            string q = "Update VoyageMP from " + updater.CurrentVersion + " to " + u.Version + "?\r\n\r\n" + (u.Notes.Length > 0 ? "What's new:\r\n" + u.Notes + "\r\n" : "")
                + "The other player needs " + u.Version + " too. Your current version is kept, so you can go back.";
            if (MessageBox.Show(this, q, "VoyageMP", MessageBoxButtons.YesNo) != DialogResult.Yes) return;
            updateStatus.Text = "Downloading VoyageMP " + u.Version + "...";
            Replace(() => updater.Apply(u), "updated to " + u.Version);
        }

        void BackClicked()
        {
            if (Saves.GameRunning()) { MessageBox.Show(this, "Close the game first.", "VoyageMP"); return; }
            string prev = updater.PreviousVersion;
            if (prev == null || MessageBox.Show(this, "Go back to VoyageMP " + prev + "? The other player needs the same version.", "VoyageMP", MessageBoxButtons.YesNo) != DialogResult.Yes) return;
            Replace(() => updater.GoBack(), "went back to " + prev);
        }

        // runs in the background; then the launcher that is now in place takes over
        void Replace(Action work, string done)
        {
            updateBusy = true;
            hostBtn.Enabled = joinBtn.Enabled = installBtn.Enabled = uninstallBtn.Enabled = playBtn.Enabled = false;
            RefreshUpdate();
            ThreadPool.QueueUserWorkItem(_ =>
            {
                string err = null;
                try { work(); } catch (Exception e) { err = e.Message; }
                try
                {
                    BeginInvoke((Action)(() =>
                    {
                        updateBusy = false;
                        if (err != null)
                        {
                            Log("[update] failed: " + err);
                            updateStatus.Text = "Update failed - nothing was changed";
                            MessageBox.Show(this, "The update failed: " + err + "\r\n\r\nYou still have the version you had.", "VoyageMP");
                            RefreshGame();
                            return;
                        }
                        Log("[update] " + done + ", restarting");
                        var psi = new System.Diagnostics.ProcessStartInfo("powershell.exe", "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"" + Path.Combine(launcherRoot, "launcher", "VoyageMP.ps1") + "\" -AfterUpdate");
                        psi.UseShellExecute = true;
                        psi.WindowStyle = System.Diagnostics.ProcessWindowStyle.Hidden;
                        System.Diagnostics.Process.Start(psi);
                        Close();
                    }));
                }
                catch (InvalidOperationException) { }
            });
        }

        // ---------------------------------------------------------------- layout
        static GroupBox Group(string title, int height)
        {
            var g = new GroupBox();
            g.Text = title;
            g.Dock = DockStyle.Top;
            g.Height = height;
            g.Padding = new Padding(10, 6, 10, 8);
            return g;
        }

        static Button Btn(string text, int x, int y, int w)
        {
            var b = new Button();
            b.Text = text; b.Left = x; b.Top = y; b.Width = w; b.Height = 30;
            return b;
        }

        static Label Lbl(string text, int x, int y, int w)
        {
            var l = new Label();
            l.Text = text; l.Left = x; l.Top = y; l.Width = w; l.Height = 22; l.AutoEllipsis = true;
            return l;
        }

        void BuildUi()
        {
            var root = new Panel();
            root.Dock = DockStyle.Fill;
            root.Padding = new Padding(10);
            Controls.Add(root);

            logBox = new TextBox();
            logBox.Multiline = true; logBox.ReadOnly = true; logBox.ScrollBars = ScrollBars.Vertical;
            logBox.Dock = DockStyle.Fill; logBox.Font = new Font("Consolas", 8.5f);
            root.Controls.Add(logBox);

            // groups are added bottom-up because they dock to the top
            var logs = Group("5. Testing and logs", 134);
            collectLogsBtn = Btn("Collect my logs", 12, 22, 150);
            collectLogsBtn.Click += (s, e) => CollectLogs(false);
            sendLogsBtn = Btn("Send my logs to the other player", 172, 22, 240);
            sendLogsBtn.Enabled = false;
            sendLogsBtn.Click += (s, e) => CollectLogs(true);
            logStatus = Lbl("IDs, IP addresses, codes and your Windows user name are removed first.", 12, 58, 440);
            logOfferPanel = new Panel(); logOfferPanel.Left = 420; logOfferPanel.Top = 18; logOfferPanel.Width = 180; logOfferPanel.Height = 72; logOfferPanel.Visible = false;
            acceptLogsBtn = Btn("Accept logs", 0, 4, 170); acceptLogsBtn.Click += (s, e) => { logOfferPanel.Visible = false; logReceiver.Accept(); };
            declineLogsBtn = Btn("No thanks", 0, 38, 170); declineLogsBtn.Click += (s, e) => { logOfferPanel.Visible = false; logReceiver.Decline(); };
            logOfferPanel.Controls.Add(acceptLogsBtn); logOfferPanel.Controls.Add(declineLogsBtn);
            logs.Controls.Add(collectLogsBtn); logs.Controls.Add(sendLogsBtn); logs.Controls.Add(logStatus); logs.Controls.Add(logOfferPanel);
            checklistBtn = Btn("Test checklist", 12, 92, 150); checklistBtn.Click += (s, e) => OpenChecklist();
            checklistBtn.Enabled = File.Exists(ChecklistPath);
            logs.Controls.Add(checklistBtn); logs.Controls.Add(Lbl("Opens in your browser. Your answers stay on this PC.", 172, 97, 420));
            root.Controls.Add(logs);

            var play = Group("4. Start the game", 70);
            noCefBox = new CheckBox();
            noCefBox.Text = "Add -nocef (if the game closes ~10 s after starting)";
            noCefBox.Left = 12; noCefBox.Top = 28; noCefBox.AutoSize = true; noCefBox.MaximumSize = new Size(450, 0);
            noCefBox.Checked = Game.SmartAppControlOn();
            playBtn = Btn("Start game", 470, 22, 120);
            playBtn.Click += (s, e) => StartGame();
            play.Controls.Add(noCefBox); play.Controls.Add(playBtn);
            root.Controls.Add(play);

            var together = Group("3. Play together", 280);
            hostRadio = new RadioButton(); hostRadio.Text = "I'm hosting"; hostRadio.Left = 12; hostRadio.Top = 26; hostRadio.Width = 120; hostRadio.Checked = true;
            joinRadio = new RadioButton(); joinRadio.Text = "I'm joining"; joinRadio.Left = 140; joinRadio.Top = 26; joinRadio.Width = 120;
            hostRadio.CheckedChanged += (s, e) => RefreshMode();
            together.Controls.Add(hostRadio); together.Controls.Add(joinRadio);

            hostPanel = new Panel(); hostPanel.Left = 8; hostPanel.Top = 54; hostPanel.Width = 590; hostPanel.Height = 70;
            hostPanel.Controls.Add(Lbl("Save to share:", 4, 6, 100));
            saveCombo = new ComboBox(); saveCombo.DropDownStyle = ComboBoxStyle.DropDownList; saveCombo.Left = 106; saveCombo.Top = 3; saveCombo.Width = 340;
            hostPanel.Controls.Add(saveCombo);
            hostBtn = Btn("Start hosting", 456, 0, 124); hostBtn.Click += (s, e) => StartHosting();
            copyBtn = Btn("Copy code again", 456, 36, 124); copyBtn.Enabled = false; copyBtn.Click += (s, e) => CopyCode();
            hostPanel.Controls.Add(hostBtn); hostPanel.Controls.Add(copyBtn);
            hostPanel.Controls.Add(Lbl("The code goes to your clipboard - send it privately.", 4, 40, 450));
            together.Controls.Add(hostPanel);

            joinPanel = new Panel(); joinPanel.Left = 8; joinPanel.Top = 54; joinPanel.Width = 590; joinPanel.Height = 70; joinPanel.Visible = false;
            joinPanel.Controls.Add(Lbl("Code from the host:", 4, 6, 130));
            codeBox = new TextBox(); codeBox.Left = 136; codeBox.Top = 3; codeBox.Width = 310; codeBox.UseSystemPasswordChar = true;
            joinPanel.Controls.Add(codeBox);
            joinBtn = Btn("Join", 456, 0, 124); joinBtn.Click += (s, e) => StartJoining();
            joinPanel.Controls.Add(joinBtn);
            joinPanel.Controls.Add(Lbl("Paste your host's code. It is never shown or saved.", 4, 40, 450));
            together.Controls.Add(joinPanel);

            linkStatus = Lbl("Not connected", 12, 130, 440);
            stopBtn = Btn("Stop", 470, 126, 120); stopBtn.Enabled = false; stopBtn.Click += (s, e) => StopRelay();
            together.Controls.Add(linkStatus); together.Controls.Add(stopBtn);

            saveStatus = Lbl("", 12, 160, 580); saveStatus.Height = 54; saveStatus.AutoEllipsis = false;   // up to 3 lines: it carries instructions
            together.Controls.Add(saveStatus);
            offerPanel = new Panel(); offerPanel.Left = 8; offerPanel.Top = 216; offerPanel.Width = 590; offerPanel.Height = 50; offerPanel.Visible = false;
            acceptBtn = Btn("Accept the host's save", 4, 6, 200); acceptBtn.Click += (s, e) => { offerPanel.Visible = false; receiver.Accept(); };
            declineBtn = Btn("No thanks", 214, 6, 120); declineBtn.Click += (s, e) => { offerPanel.Visible = false; receiver.Decline(); };
            offerPanel.Controls.Add(acceptBtn); offerPanel.Controls.Add(declineBtn);
            together.Controls.Add(offerPanel);
            root.Controls.Add(together);

            var mod = Group("2. VoyageMP", updater != null ? 130 : 70);
            installStatus = Lbl("", 12, 28, 300);
            installBtn = Btn("Install", 330, 22, 120); installBtn.Click += (s, e) => DoInstall();
            uninstallBtn = Btn("Remove", 470, 22, 120); uninstallBtn.Click += (s, e) => DoUninstall();
            mod.Controls.Add(installStatus); mod.Controls.Add(installBtn); mod.Controls.Add(uninstallBtn);
            updateStatus = Lbl("", 12, 64, 310);
            updateBtn = Btn("Check now", 330, 58, 120); updateBtn.Click += (s, e) => UpdateClicked();
            backBtn = Btn("", 470, 58, 120); backBtn.Visible = false; backBtn.Click += (s, e) => BackClicked();
            updateBox = new CheckBox(); updateBox.Text = "Check for updates when this opens (asks github.com)"; updateBox.Left = 12; updateBox.Top = 96; updateBox.AutoSize = true;
            updateBox.Checked = Settings.CheckForUpdates;
            updateBox.CheckedChanged += (s, e) => { try { Settings.CheckForUpdates = updateBox.Checked; } catch { } };
            if (updater != null) { mod.Controls.Add(updateStatus); mod.Controls.Add(updateBtn); mod.Controls.Add(backBtn); mod.Controls.Add(updateBox); }
            root.Controls.Add(mod);

            var game = Group("1. The Last Caretaker", 70);
            gamePath = Lbl("", 12, 28, 440);
            browseBtn = Btn("Change...", 470, 22, 120); browseBtn.Click += (s, e) => Browse();
            game.Controls.Add(gamePath); game.Controls.Add(browseBtn);
            root.Controls.Add(game);
        }

        // ---------------------------------------------------------------- state
        void Log(string s)
        {
            string line = DateTime.Now.ToString("HH:mm:ss ") + s;
            logQueue.Enqueue(line);
            LogArchive.Write(line);
            lock (launcherLog) { launcherLog.AppendLine(line); if (launcherLog.Length > 400000) launcherLog.Remove(0, 200000); }
        }

        void CollectLogs(bool send)
        {
            try
            {
                string text;
                lock (launcherLog) text = launcherLog.ToString();
                string zip = Diagnostics.Collect(gameDir, relay == null ? "offline" : (hostRadio.Checked ? "host" : "joining"), text, installer.PayloadVersion);
                if (send && logSender != null) { logSender.Offer(zip); logStatus.Text = logSender.Status; }
                else
                {
                    logStatus.Text = "Saved: Documents\\VoyageMP\\MyLogs\\" + Path.GetFileName(zip);
                    System.Diagnostics.Process.Start("explorer.exe", "/select,\"" + zip + "\"");
                }
            }
            catch (Exception e) { logStatus.Text = "Could not collect logs: " + e.Message; }
        }

        // the checklist that came with this version: a local page that loads nothing from the internet
        string ChecklistPath { get { return Path.Combine(launcherRoot, "launcher", "checklist.html"); } }

        void OpenChecklist()
        {
            try
            {
                var psi = new System.Diagnostics.ProcessStartInfo(ChecklistPath);
                psi.UseShellExecute = true;
                System.Diagnostics.Process.Start(psi);
            }
            catch (Exception e) { MessageBox.Show(this, "Could not open the checklist: " + e.Message, "VoyageMP"); }
        }

        void RefreshGame()
        {
            bool ok = Game.LooksLikeGame(gameDir);
            gamePath.Text = ok ? gameDir : "Game folder not found - click Change... and pick The Last Caretaker's folder";
            string inst = ok ? Installer.InstalledVersion(gameDir) : null;
            if (!ok) installStatus.Text = "";
            else if (inst == null) installStatus.Text = "Not installed";
            else if (inst != installer.PayloadVersion) installStatus.Text = "Installed: " + inst + " (click Install)";
            else installStatus.Text = "Installed: " + inst;
            installBtn.Text = inst == null ? "Install" : (inst != installer.PayloadVersion ? "Install " + installer.PayloadVersion : "Reinstall");
            installBtn.Enabled = ok && installer.HasPayload && relay == null;
            uninstallBtn.Enabled = ok && inst != null && relay == null;
            playBtn.Enabled = ok;
            bool ready = ok && inst != null;
            hostBtn.Enabled = ready && relay == null;
            joinBtn.Enabled = ready && relay == null;
            RefreshUpdate();
            if (relay == null) LoadSaveChoices(0);   // the one SteamID folder on this PC; confirmed by Steam when hosting
        }

        void RefreshMode()
        {
            hostPanel.Visible = hostRadio.Checked;
            joinPanel.Visible = !hostRadio.Checked;
        }

        void Browse()
        {
            using (var d = new FolderBrowserDialog())
            {
                d.Description = "Pick The Last Caretaker's folder (it contains the 'Voyage' and 'Engine' folders)";
                if (d.ShowDialog(this) == DialogResult.OK)
                {
                    if (Game.LooksLikeGame(d.SelectedPath)) gameDir = d.SelectedPath;
                    else MessageBox.Show(this, "That folder doesn't contain the game.", "VoyageMP");
                    RefreshGame();
                }
            }
        }

        void DoInstall()
        {
            try { MessageBox.Show(this, installer.Install(gameDir, Log), "VoyageMP"); }
            catch (Exception e) { MessageBox.Show(this, "Install failed: " + e.Message, "VoyageMP"); }
            RefreshGame();
        }

        void DoUninstall()
        {
            if (MessageBox.Show(this, "Remove VoyageMP from the game?", "VoyageMP", MessageBoxButtons.YesNo) != DialogResult.Yes) return;
            try { MessageBox.Show(this, installer.Uninstall(gameDir, Log), "VoyageMP"); }
            catch (Exception e) { MessageBox.Show(this, "Remove failed: " + e.Message, "VoyageMP"); }
            RefreshGame();
        }

        readonly System.Diagnostics.Stopwatch startedAt = new System.Diagnostics.Stopwatch();
        void StartGame()
        {
            // the game takes a while to show anything: a second click used to start a second copy on top of the first
            if (Saves.GameRunning())
            {
                Log("[game] not started: it is already running");
                MessageBox.Show(this, "The game is already running (it can take a minute to appear).\r\n\r\nIf you can't see it, end "
                    + "\"VoyageSteam-Win64-Shipping\" in Task Manager, then try again.", "VoyageMP");
                return;
            }
            if (startedAt.IsRunning && startedAt.ElapsedMilliseconds < 20000) return;
            startedAt.Restart();
            SnapshotGameLogs("kept before starting the game");
            try { Game.Start(gameDir, noCefBox.Checked); Log("[game] started" + (noCefBox.Checked ? " with -nocef" : "")); }
            catch (Exception e) { startedAt.Reset(); MessageBox.Show(this, "Could not start the game: " + e.Message, "VoyageMP"); }
        }

        // ---------------------------------------------------------------- hosting / joining
        void LoadSaveChoices(ulong steamId)
        {
            saveCombo.Items.Clear();
            saveCombo.Items.Add("(don't share a save)");
            foreach (var s in Saves.List(Saves.UserFolder(Saves.DefaultRoot(), steamId))) saveCombo.Items.Add(s);
            saveCombo.SelectedIndex = saveCombo.Items.Count > 1 ? 1 : 0;
        }

        void StartHosting() { StartRelay(true, null); }

        void StartJoining()
        {
            string code = codeBox.Text.Trim();
            codeBox.Text = "";
            if (code.Length == 0) { MessageBox.Show(this, "Paste the code from your host first.", "VoyageMP"); return; }
            StartRelay(false, code);
        }

        void StartRelay(bool host, string code)
        {
            var o = new RelayOptions();
            o.Host = host; o.Steam = true; o.GameDir = gameDir; o.IoDir = Game.IoDir(gameDir); o.Code = code;
            o.Version = Installer.InstalledVersion(gameDir);
            var r = new Relay(o, Log);
            relay = r;
            hostBtn.Enabled = joinBtn.Enabled = installBtn.Enabled = uninstallBtn.Enabled = false;
            hostRadio.Enabled = joinRadio.Enabled = false;
            stopBtn.Enabled = true;
            RefreshUpdate();
            linkStatus.Text = "Starting (connecting to Steam)...";
            r.Control += line => controlQueue.Enqueue(line);
            r.PeerConnected += () => controlQueue.Enqueue("#peer");
            ThreadPool.QueueUserWorkItem(_ =>
            {
                try
                {
                    r.Prepare();
                    BeginInvoke((Action)(() => OnPrepared(r)));
                }
                catch (Exception e)
                {
                    string msg = e.Message;
                    BeginInvoke((Action)(() => { Log("[relay] " + msg); MessageBox.Show(this, msg, "VoyageMP"); StopRelay(); }));
                }
            });
        }

        void OnPrepared(Relay r)
        {
            if (relay != r) return;
            if (r.Code != null) { hostCode = r.Code; CopyCode(); copyBtn.Enabled = true; clipboardCleared = false; }
            if (relay.MySteamId != 0 && hostRadio.Checked) LoadSaveChoicesKeepingPick(relay.MySteamId);
            sender = null; receiver = null;
            logSender = new LogSender(r);
            logReceiver = new LogReceiver(r);
            logReceiver.OfferArrived += () => { logStatus.Text = logReceiver.Status; logOfferPanel.Visible = true; };
            if (hostRadio.Checked)
            {
                sender = new SaveSender(r, Log);
                var pick = saveCombo.SelectedItem as SaveSlot;
                // only offer a save from this Steam account's own folder
                if (pick != null && Path.GetFileName(Path.GetDirectoryName(pick.Path)) != r.MySteamId.ToString()) pick = null;
                if (pick == null)
                {
                    sender.NoSave("nosave", "Not sharing a save: pick one above, then Stop and Host again, so your friend gets it.");
                    Log("[saves] no save picked - your friend will be told");
                }
                else
                {
                    try { sender.Offer(pick); }
                    catch (Exception e)
                    {
                        sender.NoSave("unreadable", "Could not share " + pick.Label + ": " + e.Message);
                        Log("[saves] could not offer " + pick.Label + ": " + e.Message);
                    }
                }
            }
            else
            {
                receiver = new SaveReceiver(r, Saves.DefaultRoot(), Log);
                receiver.OfferArrived += ShowOffer;
                receiver.Completed += InstallReceivedSave;
            }
            r.Start();
        }

        void LoadSaveChoicesKeepingPick(ulong steamId)
        {
            // the list could only be read once Steam told us which save folder is ours
            if (saveCombo.Items.Count <= 1) LoadSaveChoices(steamId);
        }

        void CopyCode()
        {
            if (hostCode == null) return;
            try { Clipboard.SetText(hostCode); Log("[relay:host] session code copied to the clipboard (not shown on screen)"); }
            catch { MessageBox.Show(this, "Could not use the clipboard.", "VoyageMP"); }
        }

        void StopRelay()
        {
            var r = relay;
            relay = null;
            sender = null; receiver = null; logSender = null; logReceiver = null;
            if (r != null) { try { r.Stop(); } catch { } try { r.DisposeSteamIfUnused(); } catch { } }
            hostCode = null;
            if (!IsDisposed)
            {
                stopBtn.Enabled = false; copyBtn.Enabled = false; offerPanel.Visible = false; logOfferPanel.Visible = false; sendLogsBtn.Enabled = false;
                hostRadio.Enabled = joinRadio.Enabled = true;
                linkStatus.Text = "Not connected";
                saveStatus.Text = "";
                RefreshGame();
            }
        }

        // ---------------------------------------------------------------- saves on the joining side
        void ShowOffer()
        {
            string folder = receiver.UserFolder;
            string target = receiver.OfferToken.StartsWith("AutoSave_") ? "autosave " + receiver.OfferToken.Substring(9) : "save slot " + receiver.OfferToken;
            SaveSlot existing = null;
            foreach (var s in Saves.List(folder)) if (s.Token == receiver.OfferToken) existing = s;
            saveStatus.Text = "The host is sharing their save (" + (receiver.OfferSize / 1048576.0).ToString("0.0") + " MB) for your " + target
                + (existing != null ? " - replaces yours from " + existing.Modified.ToString("yyyy-MM-dd") + " (backed up first)" : "");
            offerPanel.Visible = true;
        }

        byte[] pendingSave;

        void InstallReceivedSave(byte[] data)
        {
            pendingSave = data;
            TryInstallPending();
        }

        void TryInstallPending()
        {
            if (pendingSave == null || receiver == null) return;
            if (Saves.GameRunning())
            {
                saveStatus.Text = "Save received. Close the game to put it in place (this happens automatically).";
                return;
            }
            try
            {
                string folder = receiver.UserFolder;
                if (folder == null) throw new InvalidOperationException("your save folder was not found");
                string backup = Saves.Backup(folder);
                Saves.Install(folder, receiver.OfferToken, pendingSave);
                pendingSave = null;
                receiver.ConfirmInstalled();
                string where = receiver.OfferToken.StartsWith("AutoSave_") ? "autosave " + receiver.OfferToken.Substring(9) : "save slot " + receiver.OfferToken;
                saveStatus.Text = "Host's save installed in your " + where + ". Start the game and load that save (Continue should pick it). "
                    + "If Steam asks about a Cloud conflict, keep the files on this PC. Old saves: Documents\\VoyageMP\\SaveBackups.";
                Log("[saves] installed the host's save; backup: " + Path.GetFileName(backup));
            }
            catch (Exception e)
            {
                saveStatus.Text = "Could not install the save: " + e.Message;
                pendingSave = null;
            }
        }

        bool gameWasRunning;
        DateTime lastGameCheck = DateTime.MinValue;

        void SnapshotGameLogs(string why)
        {
            try { string p = LogArchive.SnapshotGameLogs(gameDir); if (p != null) Log("[logs] game log " + why + ": " + Path.GetFileName(p)); }
            catch { }
        }

        // ---------------------------------------------------------------- timer
        void OnTick()
        {
            string s;
            int n = 0;
            while (n++ < 50 && logQueue.TryDequeue(out s))
            {
                logBox.AppendText(s + Environment.NewLine);
                if (logBox.TextLength > 60000) logBox.Text = logBox.Text.Substring(30000);
            }
            while (controlQueue.TryDequeue(out s))
            {
                if (s == "#peer")
                {
                    // once the friend is connected the code is no longer needed on the clipboard
                    if (hostCode != null && !clipboardCleared)
                    {
                        try { if (Clipboard.ContainsText() && Clipboard.GetText() == hostCode) Clipboard.Clear(); } catch { }
                        clipboardCleared = true;
                    }
                    continue;
                }
                if (s.StartsWith("LOGS "))
                {
                    if (logSender != null) logSender.OnControl(s);
                    if (logReceiver != null) logReceiver.OnControl(s);
                    continue;
                }
                if (sender != null) sender.OnControl(s);
                if (receiver != null) receiver.OnControl(s);
            }
            // the game closed (however it was started): keep its log before the next start overwrites it
            if ((DateTime.UtcNow - lastGameCheck).TotalSeconds > 3)
            {
                lastGameCheck = DateTime.UtcNow;
                bool running = Saves.GameRunning();
                if (gameWasRunning && !running) SnapshotGameLogs("kept after the game closed");
                gameWasRunning = running;
            }
            if (sender != null) sender.Tick();
            if (logSender != null) { logSender.Tick(); if (logSender.Status != "") logStatus.Text = logSender.Status; }
            if (logReceiver != null) { logReceiver.Tick(); if (logReceiver.Status != "" && !logOfferPanel.Visible) logStatus.Text = logReceiver.Status; }
            if (receiver != null) { receiver.Tick(); if (pendingSave != null && (Environment.TickCount & 1023) < 60) TryInstallPending(); }
            var r = relay;
            if (r != null)
            {
                string st = r.State;
                sendLogsBtn.Enabled = st == "connected";
                if (st == "connected") linkStatus.Text = "Connected" + (r.Route == "relayed" ? " - relayed through Steam (IP addresses hidden)" : "");
                else if (st == "waiting") linkStatus.Text = r.Code != null ? "Waiting for your friend to join" : "Connecting to the host...";
                else if (st == "mismatch") linkStatus.Text = "Different versions: you have " + Installer.InstalledVersion(gameDir) + ", they have " + (r.PeerVersion ?? "one before 0.14.0");
                else if (st == "failed") linkStatus.Text = "Stopped: " + r.Error;
                if (sender != null && sender.Status != "") saveStatus.Text = sender.Status;
                else if (receiver != null && receiver.Status != "" && !offerPanel.Visible && pendingSave == null) saveStatus.Text = receiver.Status;
            }
        }
    }
}
