oh-my-posh init pwsh --config ~/.dotfiles/ohmyposh/gruvbox-dark.omp.json | Invoke-Expression

# --- Completion ----------------------------------------------------------------
# Tab opens a navigable menu instead of cycling one match at a time
Set-PSReadLineKeyHandler -Key Tab -Function MenuComplete

# Type-ahead suggestions from history + predictor plugins (F2 toggles List/Inline)
if (Get-Module CompletionPredictor -ListAvailable) {
    Import-Module CompletionPredictor   # feeds tab-completion results (e.g. $_.FullName) into the list
}
if (-not [Console]::IsOutputRedirected) {   # predictions need a real terminal
    Set-PSReadLineOption -PredictionSource HistoryAndPlugin
    Set-PSReadLineOption -PredictionViewStyle ListView
}

# Remove the default PowerShell alias first
if (Test-Path Alias:ls) { Remove-Item Alias:ls -Force }

function ls { eza -l --icons=auto --git --group-directories-first @args }
function la { eza -la --icons=auto --git --group-directories-first @args }
function lt { eza --tree --level=2 --icons=auto @args }

# oh-my-posh calls this before every prompt. Turn off any mouse tracking a TUI
# (nvim, fzf, ...) left enabled, otherwise clicks print junk like [M#C9
function Set-PoshContext {
    [Console]::Write("`e[?1000l`e[?1002l`e[?1003l`e[?1005l`e[?1006l`e[?1015l")
}

function su {
    param(
        [Parameter(ValueFromRemainingArguments = $true)]
        [string[]]$Command
    )

    # Detect whether you are using PowerShell 7+ (pwsh) or Windows PowerShell 5.1 (powershell)
    $shell = if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh' } else { 'powershell' }

    if (-not $Command) {
        # If no command is provided, just open a new Admin PowerShell window in the current folder
        Start-Process $shell -Verb RunAs -ArgumentList "-NoExit", "-Command", "Set-Location '$PWD'"
    } else {
        # Run the specific command in an elevated window and keep it open so you can read the output
        $cmdString = $Command -join ' '
        Start-Process $shell -Verb RunAs -ArgumentList "-Command", "Set-Location '$PWD'; $cmdString"
    }
}

function Run_SDIApp {
    param(
        [string]$Root = "C:\level3\exe"
    )

    $StatsFile = "$env:LOCALAPPDATA\fzf-launcher\usage.json"

    if (!(Test-Path $StatsFile)) {
        New-Item -ItemType Directory `
            -Path (Split-Path $StatsFile) `
            -Force | Out-Null

        '{}' | Set-Content $StatsFile
    }

    $Usage = Get-Content $StatsFile -Raw | ConvertFrom-Json -AsHashtable

    $Apps = Get-ChildItem $Root -Filter *.exe -File -Recurse

    $Selection = $Apps |
    ForEach-Object {
        [PSCustomObject]@{
            Path  = $_.FullName
            Name  = $_.BaseName
            Count = if ($Usage.ContainsKey($_.FullName)) {
                $Usage[$_.FullName]
            } else {
                0
            }
        }
    } |
    Sort-Object `
        @{Expression='Count'; Descending=$true},
        @{Expression='Name'; Descending=$false} |
    ForEach-Object {
        "{0,6} {1}" -f $_.Count, $_.Path
    } |
    fzf `
        --prompt="Launch > " `
        --height=40% `
        --layout=reverse

    if ($Selection) {
        $Path = $Selection -replace '^\s*\d+\s+', ''

        Start-Process $Path

        $Usage[$Path] = ($Usage[$Path] ?? 0) + 1

        $Usage |
            ConvertTo-Json |
            Set-Content $StatsFile
    }
}
