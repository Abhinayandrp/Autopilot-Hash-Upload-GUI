<#
.SYNOPSIS
    Autopilot Device Hash Gather Utility

.DESCRIPTION
    A Windows Forms tool to gather device information, copy required libraries, and upload the
    Windows Autopilot hardware hash to Intune.

    Authentication: Uses the bundled AzureAD module to auto-create an App Registration on first run
    (same pattern as the Bulk App Upload project). No manual app creation or portal work needed.
    Credentials are saved to AutopilotApp_Config.json for reuse.

    The upload runs in a background thread so the UI stays responsive.

.VERSION
    2.0.0

.AUTHOR
    Abhinay Pal

.LASTUPDATED
    2026-04-13

#>

# ─── Script Directory ───
function Get-ScriptDirectory {
    if ($ScriptDir -and $ScriptDir -ne '') { return $ScriptDir }
    elseif ($MyInvocation.MyCommand.Path) { return (Split-Path -Parent $MyInvocation.MyCommand.Path) }
    elseif ($HostInvocation -and $HostInvocation.MyCommand.Path) { return (Split-Path -Parent $HostInvocation.MyCommand.Path) }
    elseif ($env:SCRIPT_DIR) { return $env:SCRIPT_DIR }
    else { return (Get-Location).Path }
}
$ScriptDir = Get-ScriptDirectory

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Web

# Force DPI-unaware so Windows bitmap-scales the whole UI uniformly
try {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public class DpiCompat {
    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
    public static readonly IntPtr DPI_AWARENESS_CONTEXT_UNAWARE = new IntPtr(-1);
}
"@ -ErrorAction SilentlyContinue
    [DpiCompat]::SetProcessDpiAwarenessContext([DpiCompat]::DPI_AWARENESS_CONTEXT_UNAWARE) | Out-Null
} catch {}

[System.Windows.Forms.Application]::EnableVisualStyles()

# ─── Logging ───
$logFolder = "C:\AutopilotLogs"
if (-not (Test-Path $logFolder)) { New-Item -Path $logFolder -ItemType Directory | Out-Null }
$timestamp = Get-Date -Format "yyyyMMdd_HHmmss"
$logFile = Join-Path $logFolder "AutopilotLog_$timestamp.txt"

# ─── Device Info ───
$comp = Get-WmiObject -Class Win32_ComputerSystem
$domain = $comp.Domain
$deviceName = $comp.Name
$model = $comp.Model
$manufacturer = (Get-WmiObject -Class Win32_ComputerSystemProduct).Vendor
if (-not $manufacturer) { $manufacturer = $comp.Manufacturer }
if (-not $manufacturer) { $manufacturer = (Get-WmiObject -Class Win32_BIOS).Manufacturer }
if (-not $manufacturer) { $manufacturer = "<unknown>" }
$serial = (Get-CimInstance win32_bios).SerialNumber

# ─── App Config Path (auto-provisioned app credentials) ───
$appConfigPath = Join-Path $ScriptDir "AutopilotApp_Config.json"

# ═══════════════════════════════════════════════════════════
# SHARED STATE (UI thread <-> background thread)
# ═══════════════════════════════════════════════════════════
$syncHash = [hashtable]::Synchronized(@{
    OutputQueue   = [System.Collections.ArrayList]::new()
    Status        = ""
    Phase         = 0       # 0=idle, 1=copying, 2=authenticating, 3=uploading, 4=done, -1=error
    Progress      = 0
    IsRunning     = $false
    ErrorOccurred = $false
    Cancelled     = $false
    ScriptDir     = $ScriptDir
    LogFile       = $logFile
    AppConfigPath = $appConfigPath
})

# ═══════════════════════════════════════════════════════════
# COLORS
# ═══════════════════════════════════════════════════════════
$accentBlue    = [System.Drawing.Color]::FromArgb(0, 120, 215)
$darkBg        = [System.Drawing.Color]::FromArgb(30, 30, 30)
$lightText     = [System.Drawing.Color]::FromArgb(220, 220, 220)
$successGreen  = [System.Drawing.Color]::FromArgb(16, 185, 129)
$errorRed      = [System.Drawing.Color]::FromArgb(239, 68, 68)
$phaseGray     = [System.Drawing.Color]::FromArgb(156, 163, 175)
$cardBg        = [System.Drawing.Color]::FromArgb(249, 250, 251)
$borderColor   = [System.Drawing.Color]::FromArgb(229, 231, 235)
$disabledBtn   = [System.Drawing.Color]::FromArgb(148, 163, 184)

# ═══════════════════════════════════════════════════════════
# MAIN FORM
# ═══════════════════════════════════════════════════════════
$form = New-Object System.Windows.Forms.Form
$form.Text = "Autopilot Hash Upload"
$form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::None
$form.Size = New-Object System.Drawing.Size(880, 660)
$form.StartPosition = "CenterScreen"
$form.BackColor = [System.Drawing.Color]::White
$form.MinimizeBox = $true
$form.MaximizeBox = $false
$form.FormBorderStyle = 'FixedSingle'

$iconPath = Join-Path $ScriptDir "icon.ico"
if (Test-Path $iconPath) {
    $form.Icon = [System.Drawing.Icon]::ExtractAssociatedIcon($iconPath)
}

# ─── Tab Control ───
$tabControl = New-Object System.Windows.Forms.TabControl
$tabControl.Location = New-Object System.Drawing.Point(0, 0)
$tabControl.Size = New-Object System.Drawing.Size(872, 598)
$tabControl.Font = New-Object System.Drawing.Font("Segoe UI", 10)

# ═══════════════════════════════════════════════════════════
# TAB 1: HASH UPLOAD
# ═══════════════════════════════════════════════════════════
$tabMain = New-Object System.Windows.Forms.TabPage
$tabMain.Text = "  Hash Upload  "
$tabMain.BackColor = [System.Drawing.Color]::White

# ─── Device Info Card (table layout) ───
$infoPanel = New-Object System.Windows.Forms.Panel
$infoPanel.Location = New-Object System.Drawing.Point(20, 12)
$infoPanel.Size = New-Object System.Drawing.Size(820, 78)
$infoPanel.BackColor = $cardBg
$tabMain.Controls.Add($infoPanel)

$infoPanel.Add_Paint({
    param($s, $e)
    $pen = New-Object System.Drawing.Pen($borderColor, 1)
    $e.Graphics.DrawRectangle($pen, 0, 0, ($s.Width - 1), ($s.Height - 1))
    $pen.Dispose()
})

$infoItems = @(
    @{ Label = "Device Name"; Value = $deviceName;    X = 10;  Y = 8 }
    @{ Label = "Domain";      Value = $domain;        X = 280; Y = 8 }
    @{ Label = "Manufacturer";Value = $manufacturer;  X = 500; Y = 8 }
    @{ Label = "Model";       Value = $model;         X = 10;  Y = 42 }
    @{ Label = "Serial No.";  Value = $serial;        X = 280; Y = 42 }
)

$lblFont  = New-Object System.Drawing.Font("Segoe UI", 8)
$valFont  = New-Object System.Drawing.Font("Segoe UI", 8.5, [System.Drawing.FontStyle]::Bold)
$lblColor = [System.Drawing.Color]::FromArgb(107, 114, 128)
$valColor = [System.Drawing.Color]::FromArgb(31, 41, 55)

foreach ($item in $infoItems) {
    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = $item.Label
    $lbl.Location = New-Object System.Drawing.Point($item.X, $item.Y)
    $lbl.Size = New-Object System.Drawing.Size(90, 14)
    $lbl.Font = $lblFont
    $lbl.ForeColor = $lblColor
    $lbl.BackColor = $cardBg
    $infoPanel.Controls.Add($lbl)

    $val = New-Object System.Windows.Forms.Label
    $val.Text = $item.Value
    $val.Location = New-Object System.Drawing.Point($item.X, ($item.Y + 14))
    $val.Size = New-Object System.Drawing.Size(200, 18)
    $val.Font = $valFont
    $val.ForeColor = $valColor
    $val.BackColor = $cardBg
    $infoPanel.Controls.Add($val)
}

# ─── Phase Indicator Panel ───
$phasePanel = New-Object System.Windows.Forms.Panel
$phasePanel.Location = New-Object System.Drawing.Point(20, 96)
$phasePanel.Size = New-Object System.Drawing.Size(820, 35)
$phasePanel.BackColor = [System.Drawing.Color]::White
$tabMain.Controls.Add($phasePanel)

$phaseNames = @("Copy Libraries", "Authenticate", "Upload Hash", "Complete")
$phaseLabels = @()
$phaseCircles = @()
$phaseConnectors = @()

$phaseStartX = 15
$phaseSpacing = 200

for ($i = 0; $i -lt $phaseNames.Count; $i++) {
    # Circle indicator
    $circle = New-Object System.Windows.Forms.Panel
    $circle.Location = New-Object System.Drawing.Point(($phaseStartX + ($i * $phaseSpacing)), 4)
    $circle.Size = New-Object System.Drawing.Size(22, 22)
    $circle.BackColor = [System.Drawing.Color]::Transparent
    $circle.Tag = "pending"
    $circle.Name = "$($i + 1)"

    $circle.Add_Paint({
        param($s, $e)
        $e.Graphics.SmoothingMode = 'AntiAlias'
        $state = $s.Tag
        $brush = switch ($state) {
            "active" { New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(0, 120, 215)) }
            "done"   { New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(16, 185, 129)) }
            "error"  { New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(239, 68, 68)) }
            default  { New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(229, 231, 235)) }
        }
        $e.Graphics.FillEllipse($brush, 0, 0, 20, 20)

        if ($state -eq "done") {
            $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::White, 2)
            $e.Graphics.DrawLine($pen, 5, 10, 8, 14)
            $e.Graphics.DrawLine($pen, 8, 14, 15, 5)
            $pen.Dispose()
        }
        elseif ($state -eq "error") {
            $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::White, 2)
            $e.Graphics.DrawLine($pen, 5, 5, 15, 15)
            $e.Graphics.DrawLine($pen, 15, 5, 5, 15)
            $pen.Dispose()
        }
        else {
            $numFont = New-Object System.Drawing.Font("Segoe UI", 7, [System.Drawing.FontStyle]::Bold)
            $numBrush = if ($state -eq "active") {
                New-Object System.Drawing.SolidBrush([System.Drawing.Color]::White)
            } else {
                New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(107, 114, 128))
            }
            $sf = New-Object System.Drawing.StringFormat
            $sf.Alignment = 'Center'
            $sf.LineAlignment = 'Center'
            $rect = New-Object System.Drawing.RectangleF(0, 0, 20, 20)
            $e.Graphics.DrawString($s.Name, $numFont, $numBrush, $rect, $sf)
            $numFont.Dispose(); $numBrush.Dispose(); $sf.Dispose()
        }
        $brush.Dispose()
    })

    $phasePanel.Controls.Add($circle)
    $phaseCircles += $circle

    $pLabel = New-Object System.Windows.Forms.Label
    $pLabel.Location = New-Object System.Drawing.Point(($phaseStartX + ($i * $phaseSpacing) + 26), 5)
    $pLabel.Size = New-Object System.Drawing.Size(165, 22)
    $pLabel.Font = New-Object System.Drawing.Font("Segoe UI", 8.5)
    $pLabel.ForeColor = $phaseGray
    $pLabel.Text = $phaseNames[$i]
    $phasePanel.Controls.Add($pLabel)
    $phaseLabels += $pLabel

    if ($i -lt ($phaseNames.Count - 1)) {
        $connector = New-Object System.Windows.Forms.Panel
        $connector.Location = New-Object System.Drawing.Point(($phaseStartX + ($i * $phaseSpacing) + 165), 14)
        $connector.Size = New-Object System.Drawing.Size(25, 2)
        $connector.BackColor = $borderColor
        $phasePanel.Controls.Add($connector)
        $phaseConnectors += $connector
    }
}

# ─── Output TextBox ───
$outputBox = New-Object System.Windows.Forms.TextBox
$outputBox.Location = New-Object System.Drawing.Point(20, 136)
$outputBox.Size = New-Object System.Drawing.Size(820, 250)
$outputBox.Multiline = $true
$outputBox.ReadOnly = $true
$outputBox.ScrollBars = "Vertical"
$outputBox.Font = New-Object System.Drawing.Font("Consolas", 9)
$outputBox.BackColor = $darkBg
$outputBox.ForeColor = $lightText
$outputBox.BorderStyle = 'FixedSingle'
$tabMain.Controls.Add($outputBox)

# ─── Status Label ───
$statusLabel = New-Object System.Windows.Forms.Label
$statusLabel.Location = New-Object System.Drawing.Point(20, 394)
$statusLabel.Size = New-Object System.Drawing.Size(730, 22)
$statusLabel.Font = New-Object System.Drawing.Font("Segoe UI", 9.5)
$statusLabel.ForeColor = $phaseGray
$statusLabel.Text = "Ready to start"
$tabMain.Controls.Add($statusLabel)

# ─── Animated dots ───
$dotsLabel = New-Object System.Windows.Forms.Label
$dotsLabel.Location = New-Object System.Drawing.Point(740, 394)
$dotsLabel.Size = New-Object System.Drawing.Size(80, 22)
$dotsLabel.Font = New-Object System.Drawing.Font("Segoe UI", 9.5, [System.Drawing.FontStyle]::Bold)
$dotsLabel.ForeColor = $accentBlue
$dotsLabel.TextAlign = 'MiddleRight'
$tabMain.Controls.Add($dotsLabel)

# ─── Progress Bar (custom painted) ───
$progressPanel = New-Object System.Windows.Forms.Panel
$progressPanel.Location = New-Object System.Drawing.Point(20, 422)
$progressPanel.Size = New-Object System.Drawing.Size(820, 6)
$progressPanel.BackColor = [System.Drawing.Color]::FromArgb(243, 244, 246)
$progressPanel.GetType().GetProperty("DoubleBuffered", [System.Reflection.BindingFlags]"Instance,NonPublic").SetValue($progressPanel, $true, $null)
$tabMain.Controls.Add($progressPanel)

$script:progressValue = 0
$script:progressTarget = 0
$script:pulseOffset = 0

$progressPanel.Add_Paint({
    param($s, $e)
    $e.Graphics.SmoothingMode = 'AntiAlias'
    $bgBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(243, 244, 246))
    $e.Graphics.FillRectangle($bgBrush, 0, 0, $s.Width, $s.Height)
    $bgBrush.Dispose()

    if ($script:progressValue -gt 0) {
        $fillWidth = [math]::Max(1, [int](($script:progressValue / 100.0) * $s.Width))
        if ($fillWidth -gt 1) {
            $gradRect = New-Object System.Drawing.Rectangle(0, 0, $fillWidth, $s.Height)
            $c1 = [System.Drawing.Color]::FromArgb(0, 120, 215)
            $c2 = [System.Drawing.Color]::FromArgb(59, 130, 246)
            $gradBrush = New-Object System.Drawing.Drawing2D.LinearGradientBrush($gradRect, $c1, $c2, ([System.Drawing.Drawing2D.LinearGradientMode]::Horizontal))
            $e.Graphics.FillRectangle($gradBrush, $gradRect)
            $gradBrush.Dispose()

            # Glow sweep animation while running
            if ($syncHash.IsRunning -and $script:progressValue -lt 100) {
                $glowPos = ($script:pulseOffset % ($fillWidth + 120)) - 60
                $glowW = 80
                if ($glowPos -ge 0 -and $glowPos -lt $fillWidth) {
                    $actualW = [math]::Min($glowW, $fillWidth - $glowPos)
                    $shimBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(50, 255, 255, 255))
                    $e.Graphics.FillRectangle($shimBrush, $glowPos, 0, $actualW, $s.Height)
                    $shimBrush.Dispose()
                }
            }
        }
    }

    # Green bar on success, red on error
    if ($script:progressValue -ge 100) {
        $color = if ($syncHash.ErrorOccurred) { [System.Drawing.Color]::FromArgb(239, 68, 68) } else { [System.Drawing.Color]::FromArgb(16, 185, 129) }
        $doneBrush = New-Object System.Drawing.SolidBrush($color)
        $e.Graphics.FillRectangle($doneBrush, 0, 0, $s.Width, $s.Height)
        $doneBrush.Dispose()
    }
})

# ─── Buttons ───
$gatherButton = New-Object System.Windows.Forms.Button
$gatherButton.Location = New-Object System.Drawing.Point(20, 436)
$gatherButton.Size = New-Object System.Drawing.Size(400, 42)
$gatherButton.Text = "Start Autopilot Collection"
$gatherButton.BackColor = $accentBlue
$gatherButton.ForeColor = [System.Drawing.Color]::White
$gatherButton.Font = New-Object System.Drawing.Font("Segoe UI", 10, [System.Drawing.FontStyle]::Bold)
$gatherButton.FlatStyle = 'Flat'
$gatherButton.FlatAppearance.BorderSize = 0
$gatherButton.Cursor = [System.Windows.Forms.Cursors]::Hand
$tabMain.Controls.Add($gatherButton)

$closeButton = New-Object System.Windows.Forms.Button
$closeButton.Location = New-Object System.Drawing.Point(430, 436)
$closeButton.Size = New-Object System.Drawing.Size(410, 42)
$closeButton.Text = "Close"
$closeButton.BackColor = [System.Drawing.Color]::FromArgb(107, 114, 128)
$closeButton.ForeColor = [System.Drawing.Color]::White
$closeButton.Font = New-Object System.Drawing.Font("Segoe UI", 10, [System.Drawing.FontStyle]::Bold)
$closeButton.FlatStyle = 'Flat'
$closeButton.FlatAppearance.BorderSize = 0
$closeButton.Cursor = [System.Windows.Forms.Cursors]::Hand
$closeButton.Add_Click({ $form.Close() })
$tabMain.Controls.Add($closeButton)

# ─── Abort Button (hidden by default, replaces Close during upload) ───
$abortButton = New-Object System.Windows.Forms.Button
$abortButton.Location = New-Object System.Drawing.Point(430, 436)
$abortButton.Size = New-Object System.Drawing.Size(410, 42)
$abortButton.Text = "Abort"
$abortButton.BackColor = [System.Drawing.Color]::FromArgb(239, 68, 68)
$abortButton.ForeColor = [System.Drawing.Color]::White
$abortButton.Font = New-Object System.Drawing.Font("Segoe UI", 10, [System.Drawing.FontStyle]::Bold)
$abortButton.FlatStyle = 'Flat'
$abortButton.FlatAppearance.BorderSize = 0
$abortButton.Cursor = [System.Windows.Forms.Cursors]::Hand
$abortButton.Visible = $false
$tabMain.Controls.Add($abortButton)

# ═══════════════════════════════════════════════════════════
# TAB 2: SETTINGS
# ═══════════════════════════════════════════════════════════
$tabIni = New-Object System.Windows.Forms.TabPage
$tabIni.Text = "  Settings  "
$tabIni.BackColor = [System.Drawing.Color]::White

$iniHeading = New-Object System.Windows.Forms.Label
$iniHeading.Text = "Configuration"
$iniHeading.Location = New-Object System.Drawing.Point(20, 12)
$iniHeading.Size = New-Object System.Drawing.Size(400, 30)
$iniHeading.Font = New-Object System.Drawing.Font("Segoe UI", 13, [System.Drawing.FontStyle]::Bold)
$iniHeading.ForeColor = [System.Drawing.Color]::FromArgb(31, 41, 55)
$tabIni.Controls.Add($iniHeading)

$iniSubHeading = New-Object System.Windows.Forms.Label
$iniSubHeading.Text = "Authentication is handled automatically via browser login. No client secrets needed."
$iniSubHeading.Location = New-Object System.Drawing.Point(20, 42)
$iniSubHeading.Size = New-Object System.Drawing.Size(600, 20)
$iniSubHeading.Font = New-Object System.Drawing.Font("Segoe UI", 8.5)
$iniSubHeading.ForeColor = $phaseGray
$tabIni.Controls.Add($iniSubHeading)

$iniTextBoxes = @{}
$toolTip = New-Object System.Windows.Forms.ToolTip
$toolTip.InitialDelay = 300

# ─── Tenant ID (masked) ───
$tenantLbl = New-Object System.Windows.Forms.Label
$tenantLbl.Text = "Tenant ID"
$tenantLbl.Location = New-Object System.Drawing.Point(20, 75)
$tenantLbl.Size = New-Object System.Drawing.Size(100, 24)
$tenantLbl.Font = New-Object System.Drawing.Font("Segoe UI", 9.5, [System.Drawing.FontStyle]::Bold)
$tenantLbl.ForeColor = [System.Drawing.Color]::FromArgb(55, 65, 81)
$tabIni.Controls.Add($tenantLbl)

# Tenant ID container panel (textbox + eye button inside)
$tenantPanel = New-Object System.Windows.Forms.Panel
$tenantPanel.Location = New-Object System.Drawing.Point(130, 73)
$tenantPanel.Size = New-Object System.Drawing.Size(400, 22)
$tenantPanel.BackColor = [System.Drawing.Color]::White
$tenantPanel.BorderStyle = 'FixedSingle'
$tabIni.Controls.Add($tenantPanel)

$tenantTxt = New-Object System.Windows.Forms.TextBox
$tenantTxt.Location = New-Object System.Drawing.Point(0, 0)
$tenantTxt.Size = New-Object System.Drawing.Size(370, 20)
$tenantTxt.Font = New-Object System.Drawing.Font("Segoe UI", 9.5)
$tenantTxt.BackColor = [System.Drawing.Color]::White
$tenantTxt.ForeColor = [System.Drawing.Color]::FromArgb(30, 30, 30)
$tenantTxt.BorderStyle = 'None'
$tenantTxt.UseSystemPasswordChar = $true
$tenantPanel.Controls.Add($tenantTxt)
$toolTip.SetToolTip($tenantTxt, "Azure AD Tenant ID (leave empty to auto-detect from login)")
$iniTextBoxes["Tenant"] = $tenantTxt

# Toggle switch (pill shape) to show/hide Tenant ID
$togglePanel = New-Object System.Windows.Forms.Panel
$togglePanel.Location = New-Object System.Drawing.Point(366, 2)
$togglePanel.Size = New-Object System.Drawing.Size(30, 16)
$togglePanel.BackColor = [System.Drawing.Color]::White
$togglePanel.Cursor = [System.Windows.Forms.Cursors]::Hand
$togglePanel.Tag = "off"
$tenantPanel.Controls.Add($togglePanel)
$toolTip.SetToolTip($togglePanel, "Show/Hide Tenant ID")

$togglePanel.Add_Paint({
    param($s, $e)
    $g = $e.Graphics
    $g.SmoothingMode = 'AntiAlias'
    $isOn = ($s.Tag -eq "on")
    $trackColor = if ($isOn) { [System.Drawing.Color]::FromArgb(0, 120, 215) } else { [System.Drawing.Color]::FromArgb(189, 195, 199) }
    $trackBrush = New-Object System.Drawing.SolidBrush($trackColor)
    # Draw rounded track
    $r = 8
    $g.FillEllipse($trackBrush, 0, 0, $r * 2, $r * 2)
    $g.FillEllipse($trackBrush, ($s.Width - $r * 2), 0, $r * 2, $r * 2)
    $g.FillRectangle($trackBrush, $r, 0, ($s.Width - $r * 2), $s.Height)
    $trackBrush.Dispose()
    # Draw knob
    $knobBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::White)
    $knobX = if ($isOn) { $s.Width - 14 } else { 2 }
    $g.FillEllipse($knobBrush, $knobX, 2, 12, 12)
    $knobBrush.Dispose()
})

$togglePanel.Add_Click({
    if ($togglePanel.Tag -eq "off") {
        $tenantTxt.UseSystemPasswordChar = $false
        $togglePanel.Tag = "on"
    } else {
        $tenantTxt.UseSystemPasswordChar = $true
        $togglePanel.Tag = "off"
    }
    $togglePanel.Invalidate()
})

# ─── Group Tag ───
$groupLbl = New-Object System.Windows.Forms.Label
$groupLbl.Text = "Group Tag"
$groupLbl.Location = New-Object System.Drawing.Point(20, 120)
$groupLbl.Size = New-Object System.Drawing.Size(100, 24)
$groupLbl.Font = New-Object System.Drawing.Font("Segoe UI", 9.5, [System.Drawing.FontStyle]::Bold)
$groupLbl.ForeColor = [System.Drawing.Color]::FromArgb(55, 65, 81)
$tabIni.Controls.Add($groupLbl)

$groupTxt = New-Object System.Windows.Forms.TextBox
$groupTxt.Location = New-Object System.Drawing.Point(130, 118)
$groupTxt.Size = New-Object System.Drawing.Size(400, 28)
$groupTxt.Font = New-Object System.Drawing.Font("Segoe UI", 9.5)
$groupTxt.BackColor = [System.Drawing.Color]::White
$groupTxt.ForeColor = [System.Drawing.Color]::FromArgb(30, 30, 30)
$groupTxt.BorderStyle = 'FixedSingle'
$tabIni.Controls.Add($groupTxt)
$toolTip.SetToolTip($groupTxt, "Autopilot Group Tag to assign to the device")
$iniTextBoxes["GroupTag"] = $groupTxt

function Load-IniFields {
    if (Test-Path $appConfigPath) {
        try {
            $json = Get-Content $appConfigPath -Raw | ConvertFrom-Json
            $iniTextBoxes["Tenant"].Text   = if ($json.TenantID)  { $json.TenantID }  else { "" }
            $iniTextBoxes["GroupTag"].Text  = if ($json.GroupTag)  { $json.GroupTag }  else { "" }
        } catch {
            foreach ($key in $iniTextBoxes.Keys) { $iniTextBoxes[$key].Text = "" }
        }
    } else {
        foreach ($key in $iniTextBoxes.Keys) { $iniTextBoxes[$key].Text = "" }
    }
}

$updateIniButton = New-Object System.Windows.Forms.Button
$updateIniButton.Text = "Save Settings"
$updateIniButton.Location = New-Object System.Drawing.Point(130, 165)
$updateIniButton.Size = New-Object System.Drawing.Size(190, 38)
$updateIniButton.Font = New-Object System.Drawing.Font("Segoe UI", 9.5, [System.Drawing.FontStyle]::Bold)
$updateIniButton.BackColor = $accentBlue
$updateIniButton.ForeColor = [System.Drawing.Color]::White
$updateIniButton.FlatStyle = 'Flat'
$updateIniButton.FlatAppearance.BorderSize = 0
$updateIniButton.Cursor = [System.Windows.Forms.Cursors]::Hand
$tabIni.Controls.Add($updateIniButton)

$updateIniButton.Add_Click({
    # Load existing JSON config (if any) so we preserve app credentials
    $jsonConfig = @{}
    if (Test-Path $appConfigPath) {
        try {
            $existing = Get-Content $appConfigPath -Raw | ConvertFrom-Json
            foreach ($prop in $existing.PSObject.Properties) {
                $jsonConfig[$prop.Name] = $prop.Value
            }
        } catch {}
    }
    # Update the settings fields
    $jsonConfig["TenantID"]  = $iniTextBoxes["Tenant"].Text
    $jsonConfig["GroupTag"]  = $iniTextBoxes["GroupTag"].Text
    $jsonConfig | ConvertTo-Json | Out-File $appConfigPath -Encoding utf8
    [System.Windows.Forms.MessageBox]::Show("Settings saved!", "Success", 'OK', 'Information')
})

$tabControl.Add_SelectedIndexChanged({
    if ($tabControl.SelectedTab -eq $tabIni) { Load-IniFields }
})

# ─── Reset App button (to re-create app registration) ───
$resetAppButton = New-Object System.Windows.Forms.Button
$resetAppButton.Text = "Reset App Registration"
$resetAppButton.Location = New-Object System.Drawing.Point(330, 165)
$resetAppButton.Size = New-Object System.Drawing.Size(200, 38)
$resetAppButton.Font = New-Object System.Drawing.Font("Segoe UI", 8.5)
$resetAppButton.BackColor = [System.Drawing.Color]::FromArgb(107, 114, 128)
$resetAppButton.ForeColor = [System.Drawing.Color]::White
$resetAppButton.FlatStyle = 'Flat'
$resetAppButton.FlatAppearance.BorderSize = 0
$resetAppButton.Cursor = [System.Windows.Forms.Cursors]::Hand
$tabIni.Controls.Add($resetAppButton)

$resetAppButton.Add_Click({
    $result = [System.Windows.Forms.MessageBox]::Show(
        "This will delete the saved app credentials. On next upload, a new app registration will be created and you'll need to sign in again.`n`nContinue?",
        "Reset App Registration", 'YesNo', 'Warning')
    if ($result -eq 'Yes') {
        $p = Join-Path $ScriptDir "AutopilotApp_Config.json"
        if (Test-Path $p) { Remove-Item $p -Force }
        [System.Windows.Forms.MessageBox]::Show("App registration config removed. A new one will be created on next upload.", "Done", 'OK', 'Information')
    }
})

# ─── Auth info panel ───
$authInfoPanel = New-Object System.Windows.Forms.Panel
$authInfoPanel.Location = New-Object System.Drawing.Point(20, 220)
$authInfoPanel.Size = New-Object System.Drawing.Size(520, 105)
$authInfoPanel.BackColor = [System.Drawing.Color]::FromArgb(239, 246, 255)
$tabIni.Controls.Add($authInfoPanel)

$authInfoPanel.Add_Paint({
    param($s, $e)
    $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(191, 219, 254), 1)
    $e.Graphics.DrawRectangle($pen, 0, 0, ($s.Width - 1), ($s.Height - 1))
    $pen.Dispose()
})

$authInfoLabel = New-Object System.Windows.Forms.Label
$authInfoLabel.Location = New-Object System.Drawing.Point(12, 8)
$authInfoLabel.Size = New-Object System.Drawing.Size(496, 88)
$authInfoLabel.Font = New-Object System.Drawing.Font("Segoe UI", 8.5)
$authInfoLabel.ForeColor = [System.Drawing.Color]::FromArgb(30, 64, 175)
$authInfoLabel.Text = "Authentication: Interactive Browser Login`n`nOn first run, an App Registration is created automatically in your tenant`n(requires Global Admin or Application Admin role). Credentials are saved`nlocally for future runs. Use 'Reset App Registration' to start fresh."
$authInfoPanel.Controls.Add($authInfoLabel)

# ─── Assemble tabs ───
$tabControl.TabPages.Add($tabMain)
$tabControl.TabPages.Add($tabIni)
$form.Controls.Add($tabControl)

# ─── Footer ───
$footerLabel = New-Object System.Windows.Forms.Label
$footerLabel.Location = New-Object System.Drawing.Point(10, 600)
$footerLabel.Size = New-Object System.Drawing.Size(850, 20)
$footerLabel.Font = New-Object System.Drawing.Font("Segoe UI", 8, ([System.Drawing.FontStyle]::Bold -bor [System.Drawing.FontStyle]::Italic))
$footerLabel.ForeColor = [System.Drawing.Color]::FromArgb(156, 163, 175)
$footerLabel.TextAlign = 'MiddleRight'
$footerLabel.Text = "Developed by: Abhinay Pal"
$form.Controls.Add($footerLabel)

# ═══════════════════════════════════════════════════════════
# ANIMATION TIMER (polls syncHash, updates UI at ~20fps)
# ═══════════════════════════════════════════════════════════
$script:dotCount = 0
$script:animFrame = 0

$animTimer = New-Object System.Windows.Forms.Timer
$animTimer.Interval = 50

$animTimer.Add_Tick({
    $script:animFrame++

    # Drain output queue
    if ($syncHash.OutputQueue.Count -gt 0) {
        $batch = ""
        while ($syncHash.OutputQueue.Count -gt 0) {
            $msg = $syncHash.OutputQueue[0]
            $syncHash.OutputQueue.RemoveAt(0)
            $batch += "$msg`r`n"
        }
        $outputBox.AppendText($batch)
        $outputBox.SelectionStart = $outputBox.Text.Length
        $outputBox.ScrollToCaret()
    }

    # Status text
    if ($syncHash.Status -and $statusLabel.Text -ne $syncHash.Status) {
        $statusLabel.Text = $syncHash.Status
    }

    # Smooth progress animation
    $script:progressTarget = $syncHash.Progress
    if ($script:progressValue -lt $script:progressTarget) {
        $step = [math]::Max(0.5, ($script:progressTarget - $script:progressValue) * 0.12)
        $script:progressValue = [math]::Min($script:progressTarget, $script:progressValue + $step)
        $progressPanel.Invalidate()
    }

    # Glow sweep animation
    if ($syncHash.IsRunning) {
        $script:pulseOffset += 4
        if ($script:animFrame % 2 -eq 0) { $progressPanel.Invalidate() }
    }

    # Dots animation
    if ($syncHash.IsRunning -and ($script:animFrame % 10 -eq 0)) {
        $script:dotCount = ($script:dotCount % 3) + 1
        $dotsLabel.Text = "." * $script:dotCount
    }

    # Phase indicators
    $currentPhase = $syncHash.Phase
    if ($currentPhase -gt 0) {
        for ($i = 0; $i -lt $phaseCircles.Count; $i++) {
            $tp = $i + 1
            $oldTag = $phaseCircles[$i].Tag
            $newTag = if ($syncHash.ErrorOccurred -and $tp -eq $currentPhase) { "error" }
                      elseif ($tp -lt $currentPhase) { "done" }
                      elseif ($tp -eq $currentPhase -and $syncHash.IsRunning) { "active" }
                      elseif ($tp -eq $currentPhase -and -not $syncHash.IsRunning -and -not $syncHash.ErrorOccurred) { "done" }
                      else { "pending" }

            if ($oldTag -ne $newTag) {
                $phaseCircles[$i].Tag = $newTag
                $phaseCircles[$i].Invalidate()
                $phaseLabels[$i].ForeColor = switch ($newTag) {
                    "active" { $accentBlue }
                    "done"   { $successGreen }
                    "error"  { $errorRed }
                    default  { $phaseGray }
                }
                $phaseLabels[$i].Font = if ($newTag -eq "active") {
                    New-Object System.Drawing.Font("Segoe UI", 8.5, [System.Drawing.FontStyle]::Bold)
                } else {
                    New-Object System.Drawing.Font("Segoe UI", 8.5)
                }
            }
            if ($i -lt $phaseConnectors.Count) {
                $phaseConnectors[$i].BackColor = if ($tp -lt $currentPhase) { $successGreen } else { $borderColor }
            }
        }
    }

    # Status color
    if ($syncHash.IsRunning) { $statusLabel.ForeColor = $accentBlue }

    # Completion handling — respond immediately when IsRunning becomes false
    if (-not $syncHash.IsRunning -and $syncHash.Phase -gt 0 -and $gatherButton.Text -eq "Running...") {
        # Snap progress to 100 immediately so UI doesn't lag
        $script:progressValue = 100
        $script:progressTarget = 100
        $progressPanel.Invalidate()

        $statusLabel.ForeColor = if ($syncHash.ErrorOccurred) { $errorRed } else { $successGreen }
        $dotsLabel.Text = ""

        $gatherButton.Enabled = $true
        $gatherButton.BackColor = if ($syncHash.ErrorOccurred) { [System.Drawing.Color]::FromArgb(220, 38, 38) } else { $successGreen }
        $gatherButton.ForeColor = [System.Drawing.Color]::White
        $gatherButton.Text = if ($syncHash.ErrorOccurred) { "Retry Autopilot Collection" } else { "Completed Successfully!" }
        $abortButton.Visible = $false
        $closeButton.Visible = $true
    }
})

# ═══════════════════════════════════════════════════════════
# BACKGROUND RUNSPACE REFERENCE (for abort)
# ═══════════════════════════════════════════════════════════
$script:bgPowerShell = $null
$script:bgRunspace = $null

# ─── Abort handler ───
$abortButton.Add_Click({
    $syncHash.Cancelled = $true
    $syncHash.OutputQueue.Add("[$(Get-Date -Format 'HH:mm:ss')] [ABORT] User requested abort...") | Out-Null

    if ($script:bgPowerShell) {
        try { $script:bgPowerShell.Stop() } catch {}
        try { $script:bgPowerShell.Dispose() } catch {}
    }
    if ($script:bgRunspace) {
        try { $script:bgRunspace.Close() } catch {}
        try { $script:bgRunspace.Dispose() } catch {}
    }

    $syncHash.IsRunning = $false
    $syncHash.ErrorOccurred = $true
    $syncHash.Status = "Aborted by user."
    $syncHash.Progress = 100

    $gatherButton.Enabled = $true
    $gatherButton.BackColor = $accentBlue
    $gatherButton.Text = "Start Autopilot Collection"
    $abortButton.Visible = $false
    $closeButton.Visible = $true
})

# ═══════════════════════════════════════════════════════════
# GATHER BUTTON CLICK
# ═══════════════════════════════════════════════════════════
$gatherButton.Add_Click({
    # Disable UI
    $gatherButton.Enabled = $false
    $gatherButton.BackColor = $disabledBtn
    $gatherButton.ForeColor = [System.Drawing.Color]::White
    $gatherButton.Text = "Running..."
    $closeButton.Visible = $false
    $abortButton.Visible = $true
    $outputBox.Clear()

    # Reset state
    $script:progressValue = 0
    $script:progressTarget = 0
    $script:pulseOffset = 0
    $script:dotCount = 0
    $syncHash.OutputQueue.Clear()
    $syncHash.Status = "Initializing..."
    $syncHash.Phase = 0
    $syncHash.Progress = 2
    $syncHash.IsRunning = $true
    $syncHash.ErrorOccurred = $false
    $syncHash.Cancelled = $false

    # Reset phase visuals
    for ($i = 0; $i -lt $phaseCircles.Count; $i++) {
        $phaseCircles[$i].Tag = "pending"
        $phaseCircles[$i].Invalidate()
        $phaseLabels[$i].ForeColor = $phaseGray
        $phaseLabels[$i].Font = New-Object System.Drawing.Font("Segoe UI", 8.5)
    }
    foreach ($c in $phaseConnectors) { $c.BackColor = $borderColor }
    $progressPanel.Invalidate()

    $animTimer.Start()

    # Helper to log from the UI thread
    function Write-UILog {
        param([string]$text)
        $line = "[$(Get-Date -Format 'HH:mm:ss')] $text"
        $syncHash.OutputQueue.Add($line) | Out-Null
        Add-Content -Path $logFile -Value $line -ErrorAction SilentlyContinue
    }

    # ═══════════════════════════════════════════════════════
    # PHASE 1: Copy Libraries (UI thread — fast operation)
    # ═══════════════════════════════════════════════════════
    $syncHash.Phase = 1
    $syncHash.Status = "Copying required libraries..."
    $syncHash.Progress = 5
    Write-UILog "[Copy Libraries] Starting..."

    try {
        $folders = @("Scripts", "PackageManagement", "WindowsPowershell")
        $step = 0
        foreach ($folder in $folders) {
            $src = Join-Path $ScriptDir $folder
            if (-not (Test-Path $src)) { throw "Required folder not found: $src" }
            Write-UILog "[Copy Libraries] Copying $folder..."
            Copy-Item $src $env:ProgramFiles -Force -Recurse
            $step++
            $syncHash.Progress = 5 + [int]($step * 10)
            [System.Windows.Forms.Application]::DoEvents()
        }
        Write-UILog "[Copy Libraries] All libraries copied."
    } catch {
        Write-UILog "[ERROR] $($_.Exception.Message)"
        $syncHash.ErrorOccurred = $true
        $syncHash.Status = "Failed: $($_.Exception.Message)"
        $syncHash.Progress = 100
        $syncHash.IsRunning = $false
        $gatherButton.Enabled = $true
        $gatherButton.BackColor = $accentBlue
        $gatherButton.Text = "Start Autopilot Collection"
        $abortButton.Visible = $false
        $closeButton.Visible = $true
        return
    }

    # ═══════════════════════════════════════════════════════
    # PHASE 2: Authenticate (UI thread — needs browser popup)
    # ═══════════════════════════════════════════════════════
    $syncHash.Phase = 2
    $syncHash.Status = "Setting up authentication..."
    $syncHash.Progress = 38
    [System.Windows.Forms.Application]::DoEvents()

    # Load GroupTag and TenantId from AutopilotApp_Config.json
    $script:grouptag = ""
    $script:uploadTenantId = ""

    if (Test-Path $appConfigPath) {
        try {
            $savedCfg = Get-Content $appConfigPath -Raw | ConvertFrom-Json
            $script:grouptag = if ($savedCfg.GroupTag) { $savedCfg.GroupTag } else { "" }
            $script:uploadTenantId = if ($savedCfg.TenantID) { $savedCfg.TenantID } else { "" }
        } catch {}
    }

    if ($script:grouptag) { Write-UILog "[Authenticate] Group Tag: $($script:grouptag)" }
    else { Write-UILog "[Authenticate] No Group Tag set (device uploaded without tag)" }

    # Check for saved app credentials
    $script:appConfig = $null
    $needsNewApp = $true

    if (Test-Path $appConfigPath) {
        try {
            $script:appConfig = Get-Content $appConfigPath -Raw | ConvertFrom-Json
            if ($script:appConfig.ClientID -and $script:appConfig.ClientSecret) {
                $expiry = [datetime]::Parse($script:appConfig.SecretExpiry)
                if ($expiry -gt (Get-Date).AddDays(1)) {
                    $needsNewApp = $false
                    Write-UILog "[Authenticate] Found saved app registration: $($script:appConfig.ClientID)"
                    Write-UILog "[Authenticate] Secret valid until: $($script:appConfig.SecretExpiry)"
                } else {
                    Write-UILog "[Authenticate] Saved app secret has expired. Will re-create."
                }
            }
        } catch {
            Write-UILog "[Authenticate] Saved config invalid, will re-create."
        }
    }

    if ($needsNewApp) {
        Write-UILog "[Authenticate] No valid app credentials found. Creating app registration (one-time setup)..."
        Write-UILog "[Authenticate] A browser window will open - please sign in with your admin account."
        $syncHash.Status = "Sign in with your admin account..."
        $syncHash.Progress = 40
        [System.Windows.Forms.Application]::DoEvents()

        try {
            # ── Pure REST API with Authorization Code Flow (browser popup, no modules) ──
            # Uses the well-known "Azure AD PowerShell" public client app ID which is
            # pre-registered in every Azure AD tenant. Opens browser → user signs in →
            # redirects to http://localhost with auth code → we exchange for token.
            $wellKnownClientId = "14d82eec-204b-4c2f-b7e8-296a70dab67e"
            $tenantForAuth = if ($script:uploadTenantId) { $script:uploadTenantId } else { "organizations" }
            $redirectUri = "http://localhost"
            $scope = "https://graph.microsoft.com/Application.ReadWrite.All https://graph.microsoft.com/AppRoleAssignment.ReadWrite.All offline_access"

            # Step 1: Start a temporary HTTP listener to catch the redirect
            $port = 8400
            $listenerRunning = $false
            for ($p = 8400; $p -le 8420; $p++) {
                try {
                    $listener = New-Object System.Net.HttpListener
                    $listener.Prefixes.Add("http://localhost:$p/")
                    $listener.Start()
                    $port = $p
                    $listenerRunning = $true
                    break
                } catch {
                    continue
                }
            }
            if (-not $listenerRunning) { throw "Could not start HTTP listener on any port 8400-8420. Check firewall." }

            $redirectUri = "http://localhost:$port"
            $state = [guid]::NewGuid().ToString()

            # Step 2: Build authorization URL and open browser
            $authUrl = "https://login.microsoftonline.com/$tenantForAuth/oauth2/v2.0/authorize?" +
                "client_id=$wellKnownClientId" +
                "&response_type=code" +
                "&redirect_uri=$([System.Uri]::EscapeDataString($redirectUri))" +
                "&scope=$([System.Uri]::EscapeDataString($scope))" +
                "&state=$state" +
                "&prompt=select_account"

            Write-UILog "[Authenticate] Opening browser for sign-in..."
            Start-Process $authUrl
            [System.Windows.Forms.Application]::DoEvents()

            # Step 3: Wait for the redirect with auth code (non-blocking)
            $authCode = $null
            $deadline = (Get-Date).AddMinutes(3)
            $context = $null

            while ((Get-Date) -lt $deadline) {
                [System.Windows.Forms.Application]::DoEvents()

                # Check for incoming request (non-blocking)
                $asyncResult = $listener.BeginGetContext($null, $null)
                while (-not $asyncResult.IsCompleted) {
                    [System.Windows.Forms.Application]::DoEvents()
                    Start-Sleep -Milliseconds 100
                    if ((Get-Date) -ge $deadline) { break }
                }
                if (-not $asyncResult.IsCompleted) { break }

                $context = $listener.EndGetContext($asyncResult)
                $queryString = $context.Request.Url.Query
                $queryParams = [System.Web.HttpUtility]::ParseQueryString($queryString)

                if ($queryParams["error"]) {
                    # Send error page to browser
                    $errorHtml = "<html><body><h2>Authentication Failed</h2><p>$($queryParams['error_description'])</p><p>You can close this window.</p></body></html>"
                    $buffer = [System.Text.Encoding]::UTF8.GetBytes($errorHtml)
                    $context.Response.ContentLength64 = $buffer.Length
                    $context.Response.OutputStream.Write($buffer, 0, $buffer.Length)
                    $context.Response.OutputStream.Close()
                    $listener.Stop()
                    throw "Authentication failed: $($queryParams['error_description'])"
                }

                $authCode = $queryParams["code"]
                if ($authCode) {
                    # Send success page to browser
                    $successHtml = "<html><body><h2>Authentication Successful</h2><p>You can close this window and return to the application.</p></body></html>"
                    $buffer = [System.Text.Encoding]::UTF8.GetBytes($successHtml)
                    $context.Response.ContentLength64 = $buffer.Length
                    $context.Response.OutputStream.Write($buffer, 0, $buffer.Length)
                    $context.Response.OutputStream.Close()
                    break
                }
            }
            $listener.Stop()

            if (-not $authCode) { throw "Authentication timed out. Please try again." }
            Write-UILog "[Authenticate] Sign-in successful."

            # Step 4: Exchange auth code for access token
            $tokenBody = @{
                client_id    = $wellKnownClientId
                grant_type   = "authorization_code"
                code         = $authCode
                redirect_uri = $redirectUri
                scope        = $scope
            }
            $tokenResponse = Invoke-RestMethod -Method Post `
                -Uri "https://login.microsoftonline.com/$tenantForAuth/oauth2/v2.0/token" `
                -Body $tokenBody -ErrorAction Stop
            $accessToken = $tokenResponse.access_token

            # Extract tenant ID from the token
            $tokenParts = $accessToken.Split('.')
            $payload = $tokenParts[1]
            switch ($payload.Length % 4) { 2 { $payload += '==' } 3 { $payload += '=' } }
            $tokenData = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($payload)) | ConvertFrom-Json
            $script:uploadTenantId = $tokenData.tid
            Write-UILog "[Authenticate] Signed in to tenant: $($script:uploadTenantId)"

            $graphHeaders = @{ Authorization = "Bearer $accessToken"; "Content-Type" = "application/json" }

            $syncHash.Status = "Creating app registration..."
            $syncHash.Progress = 45
            [System.Windows.Forms.Application]::DoEvents()

            # Step 5: Check if app already exists
            $appName = "PixelTech - Autopilot Hash Upload"
            $searchUrl = "https://graph.microsoft.com/v1.0/applications?`$filter=displayName eq '$appName'"
            $searchResult = Invoke-RestMethod -Method Get -Uri $searchUrl -Headers $graphHeaders -ErrorAction Stop
            $existingApp = $searchResult.value | Select-Object -First 1

            $appObjectId = $null
            $appClientId = $null

            if ($existingApp) {
                Write-UILog "[Authenticate] App '$appName' already exists: $($existingApp.appId)"
                $appObjectId = $existingApp.id
                $appClientId = $existingApp.appId
            } else {
                Write-UILog "[Authenticate] Creating app registration '$appName'..."

                # DeviceManagementServiceConfig.ReadWrite.All app role ID (fixed across all tenants)
                $autopilotPermId = "5ac13192-7ace-4fcf-b828-1a26f28068ee"

                $appBody = @{
                    displayName = $appName
                    signInAudience = "AzureADMyOrg"
                    requiredResourceAccess = @(
                        @{
                            resourceAppId = "00000003-0000-0000-c000-000000000000"
                            resourceAccess = @(
                                @{ id = $autopilotPermId; type = "Role" }
                            )
                        }
                    )
                } | ConvertTo-Json -Depth 5

                $newApp = Invoke-RestMethod -Method Post `
                    -Uri "https://graph.microsoft.com/v1.0/applications" `
                    -Headers $graphHeaders -Body $appBody -ErrorAction Stop
                $appObjectId = $newApp.id
                $appClientId = $newApp.appId
                Write-UILog "[Authenticate] App created: $appClientId"

                # Create service principal
                Write-UILog "[Authenticate] Creating service principal..."
                $spBody = @{ appId = $appClientId } | ConvertTo-Json
                $newSP = Invoke-RestMethod -Method Post `
                    -Uri "https://graph.microsoft.com/v1.0/servicePrincipals" `
                    -Headers $graphHeaders -Body $spBody -ErrorAction Stop
                $spId = $newSP.id
                Write-UILog "[Authenticate] Service principal created: $spId"

                # Grant admin consent
                Write-UILog "[Authenticate] Granting admin consent..."
                Start-Sleep -Seconds 5
                [System.Windows.Forms.Application]::DoEvents()

                # Get Microsoft Graph service principal ID in this tenant
                $graphSPResult = Invoke-RestMethod -Method Get `
                    -Uri "https://graph.microsoft.com/v1.0/servicePrincipals?`$filter=appId eq '00000003-0000-0000-c000-000000000000'" `
                    -Headers $graphHeaders -ErrorAction Stop
                $graphSPId = $graphSPResult.value[0].id

                $consentBody = @{
                    principalId = $spId
                    resourceId  = $graphSPId
                    appRoleId   = $autopilotPermId
                } | ConvertTo-Json

                try {
                    Invoke-RestMethod -Method Post `
                        -Uri "https://graph.microsoft.com/v1.0/servicePrincipals/$spId/appRoleAssignments" `
                        -Headers $graphHeaders -Body $consentBody -ErrorAction Stop | Out-Null
                    Write-UILog "[Authenticate] Admin consent granted for DeviceManagementServiceConfig.ReadWrite.All"
                } catch {
                    Write-UILog "[Authenticate] WARNING: Could not grant admin consent: $($_.Exception.Message)"
                    Write-UILog "[Authenticate] Please go to https://entra.microsoft.com > App Registrations > '$appName' > API Permissions > Grant admin consent"
                    throw "Admin consent required. Please grant it in the Azure portal and try again."
                }
            }

            # Step 6: Create client secret
            $syncHash.Status = "Creating app credentials..."
            $syncHash.Progress = 48
            [System.Windows.Forms.Application]::DoEvents()

            Write-UILog "[Authenticate] Creating client secret..."
            $secretBody = @{
                passwordCredential = @{
                    displayName = "AutopilotHashUpload"
                    endDateTime = (Get-Date).AddYears(1).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
                }
            } | ConvertTo-Json -Depth 3

            $secretResult = Invoke-RestMethod -Method Post `
                -Uri "https://graph.microsoft.com/v1.0/applications/$appObjectId/addPassword" `
                -Headers $graphHeaders -Body $secretBody -ErrorAction Stop

            $clientSecret = $secretResult.secretText
            $secretExpiry = ([datetime]$secretResult.endDateTime).ToString("yyyy-MM-dd")
            Write-UILog "[Authenticate] Client secret created (expires: $secretExpiry)"

            Write-UILog "[Authenticate] Waiting for credential propagation..."
            $syncHash.Progress = 50
            [System.Windows.Forms.Application]::DoEvents()
            Start-Sleep -Seconds 10

            # Save config
            $cfgToSave = @{
                ClientID     = $appClientId
                ClientSecret = $clientSecret
                TenantID     = $script:uploadTenantId
                AppName      = $appName
                CreatedOn    = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
                SecretExpiry = $secretExpiry
                GroupTag     = $script:grouptag
            }
            $cfgToSave | ConvertTo-Json | Out-File $appConfigPath -Encoding utf8
            Write-UILog "[Authenticate] App credentials saved to AutopilotApp_Config.json"

            $script:appConfig = Get-Content $appConfigPath -Raw | ConvertFrom-Json
        } catch {
            Write-UILog "[ERROR] $($_.Exception.Message)"
            $syncHash.ErrorOccurred = $true
            $syncHash.Status = "Failed: $($_.Exception.Message)"
            $syncHash.Progress = 100
            $syncHash.IsRunning = $false
            $gatherButton.Enabled = $true
            $gatherButton.BackColor = $accentBlue
            $gatherButton.Text = "Start Autopilot Collection"
            $abortButton.Visible = $false
            $closeButton.Visible = $true
            return
        }
    }

    # ═══════════════════════════════════════════════════════
    # PHASE 3: Upload Hash (background runspace — slow operation)
    # ═══════════════════════════════════════════════════════
    # Pass credentials to the sync hash so the runspace can access them
    $syncHash.AppClientID     = $script:appConfig.ClientID
    $syncHash.AppClientSecret = $script:appConfig.ClientSecret
    $syncHash.AppTenantID     = $script:appConfig.TenantID
    $syncHash.GroupTag        = $script:grouptag

    $script:bgRunspace = [runspacefactory]::CreateRunspace()
    $script:bgRunspace.ApartmentState = "STA"
    $script:bgRunspace.ThreadOptions = "UseNewThread"
    $script:bgRunspace.Open()
    $script:bgRunspace.SessionStateProxy.SetVariable("syncHash", $syncHash)

    $script:bgPowerShell = [powershell]::Create()
    $script:bgPowerShell.Runspace = $script:bgRunspace

    [void]$script:bgPowerShell.AddScript({
        param($syncHash)

        function Write-Log {
            param([string]$text)
            $line = "[$(Get-Date -Format 'HH:mm:ss')] $text"
            $syncHash.OutputQueue.Add($line) | Out-Null
            Add-Content -Path $syncHash.LogFile -Value $line -ErrorAction SilentlyContinue
        }

        function Test-Cancelled {
            if ($syncHash.Cancelled) {
                Write-Log "[ABORT] Operation cancelled."
                throw "Operation cancelled by user."
            }
        }

        try {
            $syncHash.Phase = 3
            $syncHash.Status = "Uploading device hash to Intune..."
            $syncHash.Progress = 55

            $deviceSerial = (Get-CimInstance win32_bios).SerialNumber
            Write-Log "[Hash Upload] Device Serial: $deviceSerial"
            Write-Log "[Hash Upload] Using App: $($syncHash.AppClientID)"
            Write-Log "[Hash Upload] Tenant: $($syncHash.AppTenantID)"
            Write-Log "[Hash Upload] Starting upload (this may take several minutes)..."

            Set-Location "$env:ProgramFiles\Scripts\"

            Test-Cancelled

            $scriptParams = @{
                Online    = $true
                Assign    = $true
                TenantId  = $syncHash.AppTenantID
                AppId     = $syncHash.AppClientID
                AppSecret = $syncHash.AppClientSecret
            }
            if ($syncHash.GroupTag) { $scriptParams["GroupTag"] = $syncHash.GroupTag }

            $syncHash.Progress = 60

            & "$env:ProgramFiles\Scripts\Get-WindowsAutoPilotInfo.ps1" @scriptParams

            $syncHash.Progress = 95
            Write-Log "[Hash Upload] Device hash uploaded successfully!"

            # ═══════════════════════════════════════════
            # PHASE 4: Complete
            # ═══════════════════════════════════════════
            $syncHash.Phase = 4
            $syncHash.Status = "Completed successfully!"
            $syncHash.Progress = 100
            Write-Log "[Complete] Device is now registered in Intune Autopilot."

        } catch {
            if (-not $syncHash.Cancelled) {
                $errMsg = $_.Exception.Message
                Write-Log "[ERROR] $errMsg"
                $syncHash.ErrorOccurred = $true
                $syncHash.Status = "Failed: $errMsg"
                $syncHash.Progress = 100
            }
        } finally {
            $syncHash.IsRunning = $false
        }
    })

    [void]$script:bgPowerShell.AddArgument($syncHash)
    $script:bgPowerShell.BeginInvoke()
})

# ═══════════════════════════════════════════════════════════
# RUN
# ═══════════════════════════════════════════════════════════
$form.Add_FormClosing({
    $animTimer.Stop()
    $animTimer.Dispose()
    if ($script:bgPowerShell) { try { $script:bgPowerShell.Stop(); $script:bgPowerShell.Dispose() } catch {} }
    if ($script:bgRunspace) { try { $script:bgRunspace.Close(); $script:bgRunspace.Dispose() } catch {} }
})

[void]$form.ShowDialog()
