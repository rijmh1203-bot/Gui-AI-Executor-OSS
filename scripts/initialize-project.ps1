#============================================================
#  initialize-project.ps1（项目记忆初始化）
#  从模板复制 .gui-executor 到指定项目；支持 -WhatIf；
#  不覆盖现有 .gui-executor；不扫描其他项目；本轮仅创建。
#  用法：
#    .\initialize-project.ps1 -ProjectPath D:\Some\Project
#    .\initialize-project.ps1 -ProjectPath D:\Some\Project -WhatIf
#============================================================
param(
    [Parameter(Mandatory = $true)]
    [string]$ProjectPath,
    [switch]$Automatic,
    [string]$ExpectedProjectRoot = '',
    [switch]$WhatIf
)

$ErrorActionPreference = 'Continue'
$ScriptsDir = $PSScriptRoot
$ExecutorRoot = Split-Path -Parent $ScriptsDir
$TemplateDir = Join-Path $ExecutorRoot 'templates\project-memory'

if (-not (Test-Path -LiteralPath $TemplateDir)) {
    throw "模板目录不存在: $TemplateDir"
}

$resolved = [System.IO.Path]::GetFullPath($ProjectPath)
if (-not (Test-Path -LiteralPath $resolved)) {
    Write-Error "项目路径不存在: $resolved"
    exit 2
}

if ($Automatic) {
    if (-not $ExpectedProjectRoot) {
        Write-Error '自动初始化必须提供已解析的 ExpectedProjectRoot'
        exit 4
    }
    $expected = [System.IO.Path]::GetFullPath($ExpectedProjectRoot).TrimEnd('\')
    $resolved = $resolved.TrimEnd('\')
    if (-not $resolved.Equals($expected, [System.StringComparison]::OrdinalIgnoreCase)) {
        Write-Error '自动初始化目标不是已解析项目根目录'
        exit 4
    }
    $gitRoot = (& git -C $resolved rev-parse --show-toplevel 2>$null)
    if ($LASTEXITCODE -ne 0 -or -not $gitRoot -or -not ([System.IO.Path]::GetFullPath(($gitRoot | Select-Object -First 1)).TrimEnd('\').Equals($resolved, [System.StringComparison]::OrdinalIgnoreCase))) {
        Write-Error '自动初始化拒绝任意或非 Git 项目根路径'
        exit 4
    }
}

$target = Join-Path $resolved '.gui-executor'
if (Test-Path -LiteralPath $target) {
    $existing = Get-Item -LiteralPath $target -Force
    if (-not $existing.PSIsContainer -or ($existing.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        [Console]::Error.WriteLine('Project memory must be an ordinary directory.')
        exit 4
    }
    if ($Automatic) {
        Write-Output ("项目记忆已存在，保持不变: " + $target)
        exit 0
    }
    Write-Error "目标已存在 .gui-executor，不覆盖: $target"
    exit 3
}

if ($WhatIf) {
    Write-Output ("[WhatIf] 将复制模板到: " + $target)
    exit 0
}

$stage = Join-Path $resolved ('.gui-executor-init-' + [guid]::NewGuid().ToString('N'))
try {
    Copy-Item -LiteralPath $TemplateDir -Destination $stage -Recurse -ErrorAction Stop
    $record = [ordered]@{ schema_version = 1; initialized_at = (Get-Date).ToUniversalTime().ToString('o'); initializer = 'initialize-project.ps1'; template = 'templates/project-memory'; automatic = [bool]$Automatic }
    $record | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $stage 'INITIALIZATION_RECORD.json') -Encoding UTF8 -ErrorAction Stop
    try { [IO.Directory]::Move($stage, $target) }
    catch [IO.IOException] {
        if (-not $Automatic -or -not (Test-Path -LiteralPath $target -PathType Container)) { throw }
        $existing = Get-Item -LiteralPath $target -Force
        if ($existing.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw }
    }
    Write-Output ("Project memory ready at " + $target)
    exit 0
} catch {
    [Console]::Error.WriteLine('Could not initialize project memory. Check write permission and file locks, then retry.')
    exit 5
} finally {
    if ([IO.Path]::GetDirectoryName($stage) -eq $resolved -and (Test-Path -LiteralPath $stage -PathType Container)) {
        Remove-Item -LiteralPath $stage -Recurse -Force
    }
}
