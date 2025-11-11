###########################################################################################################################################################
#.SYNOPSIS
#    This script removes any issues preventing a newer version of WebView2 from installing.
#.DESCRIPTION
#   In an environment where firewalls, GPOs, and SCCM prevent certain Microsoft products, like WebView2, from updating regularly, this script aims  
#   to perform minor repairs that allow these applications to be updated via SCCM rather than their automated update process.
#
#   WebView2 is an evergreen product, meaning it should automatically update on its own. However, due to policies blocking updates, an alternative 
#   method is needed to ensure WebView2 is updated properly. Since WebView2 usually replaces itself during the normal update process, deploying a 
#   newer version via SCCM will often fail because it detects that WebView2 is already installed. To work around this, we must install WebView2 side by side.
#
#   This script removes any registry entries pointing to the older version of WebView2, allowing the newer version to be installed. It then installs 
#   the latest version from the script directory, terminates any parent process running WebView2, cleans up the older version, and restarts the terminated 
#   parent processes. This process is entirely silent.
#.NOTES
#    File Name      : WebView2_Repair_Tool.ps1
#    Author         : John Seals
#    Prerequisite   : PowerShell 5.1 or later
#    GNU GENERAL PUBLIC LICENSE (2025) - John Seals (SealsTech)
#.LINK
#   
###########################################################################################################################################################

# Step 0: Remove IFEO "Debugger" stubs that can silently block Edge/WebView2 installers
function Repair-WebView2IFEO {
    <#
    .SYNOPSIS
      Removes IFEO "Debugger" hooks that silently hijack Edge/WebView2 executables.

    .DESCRIPTION
      Deletes the 'Debugger' value under HKLM\...\Image File Execution Options for:
        - msedge.exe
        - msedgewebview2.exe
        - MicrosoftEdgeUpdate.exe
      If the key or value is absent, it does nothing. Runs silently.
    #>
    $ifeoBase = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options'
    $targets  = @('msedge.exe','msedgewebview2.exe','MicrosoftEdgeUpdate.exe')

    foreach ($name in $targets) {
        $key = Join-Path -Path $ifeoBase -ChildPath $name
        if (Test-Path -LiteralPath $key) {
            try {
                $hasDebugger = Get-ItemProperty -LiteralPath $key -Name 'Debugger' -ErrorAction SilentlyContinue
                if ($null -ne $hasDebugger) {
                    Remove-ItemProperty -LiteralPath $key -Name 'Debugger' -ErrorAction SilentlyContinue
                }
            } catch {
                # Intentionally silent; no prompts or errors by design.
            }
        }
    }
}
Repair-WebView2IFEO

# Step 1: Uninstall WebView2 by removing its registry "Clients" key(s)
# Target: HKLM\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}
# Fallback: any Clients subkey whose 'name' value contains "WebView2"
try {
    $clientsKey = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients'
    if (Test-Path -LiteralPath $clientsKey) {
        $webviewGuid = '{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}'
        Get-ChildItem -LiteralPath $clientsKey -ErrorAction SilentlyContinue | ForEach-Object {
            $remove = $false
            if ($_.PSChildName -eq $webviewGuid) { $remove = $true }
            else {
                $displayName = (Get-ItemProperty -LiteralPath $_.PsPath -Name 'name' -ErrorAction SilentlyContinue).name
                if ($displayName -like '*WebView2*') { $remove = $true }
            }
            if ($remove) {
                Remove-Item -LiteralPath $_.PsPath -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }
} catch {
    # Silent by design
}

# Step 2: Determine the script's directory (compatible with all PowerShell versions)
$scriptPath = $PSScriptRoot
if (-not $scriptPath) {
    $scriptPath = Split-Path -Parent $MyInvocation.MyCommand.Definition
}

# Step 3: Define the path for the WebView2 installer (in the same folder as this script)
$installerPath = Join-Path -Path $scriptPath -ChildPath "MicrosoftEdgeWebView2RuntimeInstallerX64.exe"

# Step 4: Reinstall WebView2 using the installer if it exists
if (Test-Path -LiteralPath $installerPath) {
    Start-Process -FilePath $installerPath -ArgumentList "/silent /install" -NoNewWindow -Wait
}

# Step 5: Find all running WebView2 processes
$webviewProcesses = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match "msedgewebview2" }

# Initialize an array to store parent processes before killing WebView2
$parentProcesses = @()

# Define a list of critical system processes that should not be killed
$excludedParents = @("explorer.exe", "svchost.exe", "services.exe", "wininit.exe", "winlogon.exe")

foreach ($process in $webviewProcesses) {
    # Get the parent process of each WebView2 instance
    $parentProcess = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
        Where-Object { $_.ProcessId -eq $process.ParentProcessId }

    # Store parent process details if it's not in the exclusion list
    if ($parentProcess -and ($parentProcess.Name -notin $excludedParents)) {
        $parentProcesses += [PSCustomObject]@{
            Name        = $parentProcess.Name
            ProcessId   = $parentProcess.ProcessId
            CommandLine = $parentProcess.CommandLine  # Store the original command line to restart it later
        }

        # Kill the WebView2 process
        Stop-Process -Id $process.ProcessId -Force -ErrorAction SilentlyContinue
    }
}

# Step 6: Kill Parent Processes (only if they are not in the excluded list)
foreach ($parent in $parentProcesses) {
    Stop-Process -Id $parent.ProcessId -Force -ErrorAction SilentlyContinue
}

# Step 7: Cleanup older versions of WebView2
# Get all folders in the WebView2 installation directory that follow a version number pattern
$items = Get-Item -Path "${env:ProgramFiles(x86)}\Microsoft\EdgeWebView\Application\*" -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match '^\d+(\.\d+)+$' }  # Match version number folders

# Find the highest version number (latest version)
$latestVersion = ($items | Sort-Object { [version]$_.Name } -Descending | Select-Object -First 1)

# Remove all WebView2 versions except the latest
$items | Where-Object { $latestVersion -and ($_.FullName -ne $latestVersion.FullName) } | ForEach-Object {
    Remove-Item -Path $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
}

# Step 8: Restart Parent Processes AFTER Cleanup (No CMD Window)
foreach ($parent in $parentProcesses) {
    if ($parent.CommandLine) {
        # Restart the parent process using its original command line, hidden from the user
        Start-Process -FilePath "cmd.exe" -ArgumentList @('/c', $parent.CommandLine) -WindowStyle Hidden -ErrorAction SilentlyContinue
    }
}
