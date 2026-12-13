# Fail-closed repository identity gate. This script is intentionally read-only.
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][ValidateSet('Source','Worktree')][string]$Stage,
    [Parameter(Mandatory = $true)][string]$ExpectedProjectRoot,
    [Parameter(Mandatory = $true)][string]$ExpectedGitRoot,
    [string]$ExpectedSourceBranch = '',
    [string]$ExpectedSourceHead = '',
    [string]$ExpectedRepositoryIdentity = '',
    [string]$ExpectedWorktree = '',
    [string]$ExpectedBranch = '',
    [string]$AllowedBaselineHead = ''
)

$ErrorActionPreference = 'Stop'
function Resolve-ReparsePath([string]$Path) {
    $full = [IO.Path]::GetFullPath($Path).Replace('/', '\').TrimEnd('\')
    $root = [IO.Path]::GetPathRoot($full)
    $current = $root.TrimEnd('\')
    foreach ($segment in $full.Substring($root.Length).Split(@('\'), [StringSplitOptions]::RemoveEmptyEntries)) {
        $candidate = Join-Path ($current + '\') $segment
        $item = Get-Item -LiteralPath $candidate -Force -ErrorAction Stop
        $targetProperty = $item.PSObject.Properties['Target']
        $target = if ($null -ne $targetProperty) { @($targetProperty.Value) | Select-Object -First 1 } else { $null }
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -and $target) {
            $targetText = [string]$target
            $current = if ([IO.Path]::IsPathRooted($targetText)) { [IO.Path]::GetFullPath($targetText) } else { [IO.Path]::GetFullPath((Join-Path (Split-Path -Parent $candidate) $targetText)) }
        } else {
            $current = $candidate
        }
    }
    return [IO.Path]::GetFullPath($current).Replace('/', '\').TrimEnd('\')
}


function Normalize-PathText([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { throw 'PATH_REQUIRED' }
    $full = [IO.Path]::GetFullPath($Path).Replace('/', '\').TrimEnd('\')
    if (-not (Test-Path -LiteralPath $full -PathType Container)) { throw ('PATH_NOT_FOUND:' + $full) }
    $resolved = Resolve-ReparsePath ([string](Resolve-Path -LiteralPath $full -ErrorAction Stop))
    return $resolved
}

function Invoke-Git([string]$Directory, [string[]]$Arguments, [switch]$AllowFailure) {
    $raw = @(& git -C $Directory @Arguments 2>&1)
    $code = [int]$LASTEXITCODE
    if ($code -ne 0 -and -not $AllowFailure) {
        throw ('GIT_COMMAND_FAILED:' + ($Arguments -join ' ') + ':' + (($raw -join ' ') -replace '[\r\n]+',' '))
    }
    $last = [string]($raw | Select-Object -Last 1)
    return [pscustomobject]@{ Code = $code; Text = $(if ($null -eq $last) { '' } else { $last.Trim() }); Raw = ($raw -join "`n") }
}

function Get-RepositoryFacts([string]$Directory) {
    $cwd = Normalize-PathText $Directory
    $top = Normalize-PathText ((Invoke-Git $cwd @('rev-parse','--show-toplevel')).Text)
    $branch = (Invoke-Git $cwd @('branch','--show-current')).Text
    $head = (Invoke-Git $cwd @('rev-parse','HEAD')).Text.ToLowerInvariant()
    $commonRaw = (Invoke-Git $cwd @('rev-parse','--git-common-dir')).Text
    $commonCandidate = if ([IO.Path]::IsPathRooted($commonRaw)) { $commonRaw } else { Join-Path $cwd $commonRaw }
    $common = Normalize-PathText $commonCandidate
    $remotes = @((Invoke-Git -Directory $cwd -Arguments @('remote')).Raw -split '[\r\n]+' | Where-Object { $_ })
    $originResult = if ('origin' -in $remotes) { Invoke-Git -Directory $cwd -Arguments @('remote','get-url','origin') } else { $null }
    $origin = if ($null -ne $originResult) { $originResult.Text.Replace('\','/').TrimEnd('/').ToLowerInvariant() } else { '' }
    $identityMaterial = ($common.ToLowerInvariant() + "`n" + $origin)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $identity = 'sha256:' + (($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($identityMaterial)) | ForEach-Object { $_.ToString('x2') }) -join '') }
    finally { $sha.Dispose() }
    return [pscustomobject]@{ cwd=$cwd; git_root=$top; branch=$branch; head=$head; git_common_dir=$common; repository_identity=$identity }
}

function Stop-Mismatch([string]$Reason, $Actual = $null) {
    $result = [ordered]@{ schema_version=1; status='BLOCKED'; failure_code='REPOSITORY_BINDING_MISMATCH'; stage=$Stage; reason=$Reason; actual=$Actual }
    Write-Output ($result | ConvertTo-Json -Depth 8 -Compress)
    exit 42
}

try {
    foreach ($name in @('GIT_DIR', 'GIT_WORK_TREE', 'GIT_COMMON_DIR', 'GIT_INDEX_FILE')) {
        if ([Environment]::GetEnvironmentVariable($name)) { Stop-Mismatch 'GIT_ENVIRONMENT_OVERRIDE_PRESENT' }
    }
    $expectedProject = Normalize-PathText $ExpectedProjectRoot
    $expectedSource = Normalize-PathText $ExpectedGitRoot
    $source = Get-RepositoryFacts $expectedSource
    if (-not [string]::Equals($source.git_root, $expectedSource, [StringComparison]::OrdinalIgnoreCase)) { Stop-Mismatch 'EXPECTED_GIT_ROOT_IS_NOT_REPOSITORY_TOPLEVEL' $source }
    if ($ExpectedSourceBranch -and $source.branch -ne $ExpectedSourceBranch) { Stop-Mismatch 'SOURCE_BRANCH_MISMATCH' $source }
    if ($ExpectedSourceHead -and $source.head -ne $ExpectedSourceHead.ToLowerInvariant()) { Stop-Mismatch 'SOURCE_HEAD_MISMATCH' $source }
    if ($ExpectedRepositoryIdentity -and $source.repository_identity -ne $ExpectedRepositoryIdentity.ToLowerInvariant()) { Stop-Mismatch 'REPOSITORY_IDENTITY_MISMATCH' $source }
    $current = Get-RepositoryFacts (Get-Location).Path
    if ($Stage -eq 'Source') {
        if (-not [string]::Equals($current.cwd, $expectedProject, [StringComparison]::OrdinalIgnoreCase)) { Stop-Mismatch 'CURRENT_DIRECTORY_MISMATCH' $current }
        if (-not [string]::Equals($current.git_root, $expectedSource, [StringComparison]::OrdinalIgnoreCase)) { Stop-Mismatch 'GIT_ROOT_MISMATCH' $current }
        if (-not [string]::Equals($current.git_common_dir, $source.git_common_dir, [StringComparison]::OrdinalIgnoreCase)) { Stop-Mismatch 'REPOSITORY_COMMON_DIR_MISMATCH' $current }
        if ($ExpectedSourceBranch -and $current.branch -ne $ExpectedSourceBranch) { Stop-Mismatch 'CURRENT_SOURCE_BRANCH_MISMATCH' $current }
        if ($ExpectedSourceHead -and $current.head -ne $ExpectedSourceHead.ToLowerInvariant()) { Stop-Mismatch 'CURRENT_SOURCE_HEAD_MISMATCH' $current }
    } else {
        if ([string]::IsNullOrWhiteSpace($ExpectedWorktree)) { Stop-Mismatch 'EXPECTED_WORKTREE_REQUIRED' $current }
        if ([string]::IsNullOrWhiteSpace($ExpectedBranch)) { Stop-Mismatch 'EXPECTED_BRANCH_REQUIRED' $current }
        $expectedWorktreePath = Normalize-PathText $ExpectedWorktree
        if (-not [string]::Equals($current.cwd, $expectedWorktreePath, [StringComparison]::OrdinalIgnoreCase)) { Stop-Mismatch 'CURRENT_WORKTREE_MISMATCH' $current }
        if (-not [string]::Equals($current.git_root, $expectedWorktreePath, [StringComparison]::OrdinalIgnoreCase)) { Stop-Mismatch 'WORKTREE_GIT_ROOT_MISMATCH' $current }
        if (-not [string]::Equals($current.git_common_dir, $source.git_common_dir, [StringComparison]::OrdinalIgnoreCase)) { Stop-Mismatch 'WORKTREE_SOURCE_REPOSITORY_MISMATCH' $current }
        if ($current.branch -ne $ExpectedBranch) { Stop-Mismatch 'WORKTREE_BRANCH_MISMATCH' $current }
        $baseline = if ($AllowedBaselineHead) { $AllowedBaselineHead } elseif ($ExpectedSourceHead) { $ExpectedSourceHead } else { $source.head }
        $ancestry = Invoke-Git -Directory $expectedWorktreePath -Arguments @('merge-base','--is-ancestor',$baseline,$current.head) -AllowFailure
        if ($ancestry.Code -ne 0) { Stop-Mismatch 'WORKTREE_BASELINE_ANCESTRY_MISMATCH' ([ordered]@{baseline=$baseline;current=$current}) }
    }
    $result = [ordered]@{ schema_version=1; status='PASSED'; failure_code=$null; stage=$Stage; source=$source; current=$current }
    Write-Output ($result | ConvertTo-Json -Depth 8 -Compress)
    exit 0
} catch { Stop-Mismatch $_.Exception.Message $null }
