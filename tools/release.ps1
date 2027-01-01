[CmdletBinding()]
param(
    [switch]$Bump,
    [switch]$Review
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Write-Info {
    param([Parameter(Mandatory)][string]$Message)
    Write-Host "[INFO] $Message"
}

function Invoke-Native {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][scriptblock]$Command
    )

    Write-Info $Name
    & $Command
    if ($LASTEXITCODE -ne 0) {
        throw "$Name 失败，退出码：$LASTEXITCODE"
    }
}

function Invoke-GitLines {
    param(
        [Parameter(Mandatory)][string]$Description,
        [Parameter(Mandatory)][string[]]$Arguments
    )

    [array]$output = @(& git @Arguments)
    if ($LASTEXITCODE -ne 0) {
        throw "无法读取 Git 状态：$Description"
    }
    return $output
}

function Get-VersionFromText {
    param([Parameter(Mandatory)][string]$Text)

    $declarationMatches = [regex]::Matches(
        $Text,
        '(?m)^[\t ]*(?:(?:export|readonly|local)[\t ]+|(?:declare|typeset)(?:[\t ]+-[^\t \r\n]+)*[\t ]+)?VPSBOX_VERSION[\t ]*='
    )
    $canonicalMatches = [regex]::Matches(
        $Text,
        '(?m)^VPSBOX_VERSION="(v[0-9]+\.[0-9]+\.[0-9]+)"\r?$'
    )
    if ($declarationMatches.Count -ne 1 -or $canonicalMatches.Count -ne 1) {
        throw 'vpsbox.sh 必须且只能包含一个格式正确的 VPSBOX_VERSION。'
    }
    return $canonicalMatches[0].Groups[1].Value
}

function Get-ReadmeVersionFromText {
    param([Parameter(Mandatory)][string]$Text)

    $summaryMatches = [regex]::Matches(
        $Text,
        '(?m)^当前版本：`(v[0-9]+\.[0-9]+\.[0-9]+)`\r?$'
    )
    $menuMatches = [regex]::Matches(
        $Text,
        '(?m)^ vpsbox (v[0-9]+\.[0-9]+\.[0-9]+) +快捷命令: vpsbox\r?$'
    )
    if ($summaryMatches.Count -ne 1 -or $menuMatches.Count -ne 1) {
        throw 'README.md 必须且只能包含一个规范的当前版本和一个主菜单版本。'
    }

    $summaryVersion = $summaryMatches[0].Groups[1].Value
    $menuVersion = $menuMatches[0].Groups[1].Value
    if ($summaryVersion -cne $menuVersion) {
        throw "README.md 两处版本不一致：当前版本为 $summaryVersion，主菜单示例为 $menuVersion。"
    }
    return $summaryVersion
}

function Set-ReadmeVersionInText {
    param(
        [Parameter(Mandatory)][string]$Text,
        [Parameter(Mandatory)][string]$Version
    )

    [void](Get-ReadmeVersionFromText -Text $Text)
    if ($Version -notmatch '^v[0-9]+\.[0-9]+\.[0-9]+$') {
        throw "README.md 目标版本号格式不正确：$Version"
    }

    $updated = [regex]::Replace(
        $Text,
        '(?m)^当前版本：`v[0-9]+\.[0-9]+\.[0-9]+`(\r?)$',
        ('当前版本：`{0}`$1' -f $Version)
    )
    return [regex]::Replace(
        $updated,
        '(?m)^ vpsbox v[0-9]+\.[0-9]+\.[0-9]+( +快捷命令: vpsbox\r?)$',
        (' vpsbox {0}$1' -f $Version)
    )
}

function Get-NextPatchVersion {
    param([Parameter(Mandatory)][string]$Version)

    if ($Version -notmatch '^v([0-9]+)\.([0-9]+)\.([0-9]+)$') {
        throw "版本号格式不正确：$Version"
    }
    $major = [int]$Matches[1]
    $minor = [int]$Matches[2]
    $patch = [int]$Matches[3]
    if ($patch -gt 99) {
        throw "补丁版本号必须在 0-99 范围内：$Version"
    }
    if ($patch -eq 99) {
        $minor += 1
        $patch = 0
    }
    else {
        $patch += 1
    }
    return 'v{0}.{1}.{2}' -f $major, $minor, $patch
}

function Get-HeadVersion {
    [array]$headLines = @(Invoke-GitLines `
            -Description 'HEAD 中的 vpsbox.sh' `
            -Arguments @('show', 'HEAD:vpsbox.sh'))
    return Get-VersionFromText -Text ($headLines -join "`n")
}

function Get-LocalUpstream {
    [array]$refLines = @(
        & git rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>$null
    )
    if ($LASTEXITCODE -ne 0 -or $refLines.Count -ne 1 -or
        [string]::IsNullOrWhiteSpace([string]$refLines[0])) {
        throw (
            '当前分支未配置本地 upstream，无法确定发布版本。' +
            '请先配置 upstream，或仅使用 -Review 进行只读审查。'
        )
    }

    [array]$commitLines = @(& git rev-parse --verify '@{u}^{commit}' 2>$null)
    if ($LASTEXITCODE -ne 0 -or $commitLines.Count -ne 1 -or
        [string]$commitLines[0] -notmatch '^(?:[0-9a-fA-F]{40}|[0-9a-fA-F]{64})$') {
        throw '无法解析当前分支的本地 upstream 提交。'
    }

    return [pscustomobject]@{
        Ref = ([string]$refLines[0]).Trim()
        Commit = ([string]$commitLines[0]).Trim()
    }
}

function Get-GitAheadBehind {
    param([Parameter(Mandatory)][string]$UpstreamCommit)

    [array]$countLines = @(Invoke-GitLines `
            -Description 'HEAD 与本地 upstream 的 ahead/behind 状态' `
            -Arguments @(
                'rev-list', '--left-right', '--count',
                "HEAD...$UpstreamCommit"
            ))
    if ($countLines.Count -ne 1 -or
        [string]$countLines[0] -notmatch '^\s*([0-9]+)\s+([0-9]+)\s*$') {
        throw '无法解析 HEAD 与本地 upstream 的 ahead/behind 状态。'
    }

    return [pscustomobject]@{
        Ahead = [long]$Matches[1]
        Behind = [long]$Matches[2]
    }
}

function Get-VersionFromGitCommit {
    param([Parameter(Mandatory)][string]$Commit)

    if ($Commit -notmatch '^(?:[0-9a-fA-F]{40}|[0-9a-fA-F]{64})$') {
        throw '用于读取版本的 Git 提交格式不正确。'
    }
    [array]$versionLines = @(Invoke-GitLines `
            -Description "$Commit 中的 vpsbox.sh" `
            -Arguments @('show', "${Commit}:vpsbox.sh"))
    return Get-VersionFromText -Text ($versionLines -join "`n")
}

function Get-ReleaseTargetVersion {
    param(
        [Parameter(Mandatory)][long]$Ahead,
        [Parameter(Mandatory)][long]$Behind,
        [Parameter(Mandatory)][bool]$HasChanges,
        [Parameter(Mandatory)][string]$HeadVersion,
        [Parameter(Mandatory)][string]$CurrentVersion,
        [Parameter(Mandatory)][string]$UpstreamVersion,
        [Parameter(Mandatory)][string]$UpstreamRef,
        [switch]$AllowBump
    )

    if ($Ahead -lt 0 -or $Behind -lt 0) {
        throw 'ahead/behind 计数不得为负数。'
    }
    if ($Behind -gt 0) {
        if ($Ahead -gt 0) {
            throw (
                "当前 HEAD 与本地 upstream $UpstreamRef 已分叉" +
                "（ahead $Ahead / behind $Behind），请先处理分叉再发布。"
            )
        }
        throw (
            "当前 HEAD 落后于本地 upstream $UpstreamRef $Behind 个提交，" +
            '请先同步分支再发布。'
        )
    }
    # 一次发布只相对本地 upstream 前进一版。重试时 HEAD 可能已经是发布提交。
    $target = Get-NextPatchVersion -Version $UpstreamVersion
    if ($Ahead -eq 0 -and -not $HasChanges) {
        $target = $UpstreamVersion
    }
    if ($HeadVersion -cnotin $UpstreamVersion, $target) {
        throw "HEAD 版本 $HeadVersion 与 $UpstreamRef 的 $UpstreamVersion 不匹配，允许的发布版本为 $target。"
    }
    if ($CurrentVersion -ceq $target) {
        return $target
    }
    if ($CurrentVersion -ceq $UpstreamVersion -and $HeadVersion -ceq $UpstreamVersion) {
        if ($AllowBump) { return $target }
        throw "待发布改动需要从 $UpstreamVersion 升至 $target，请运行 .\tools\release.ps1 -Bump。"
    }
    throw "工作区版本 $CurrentVersion 不符合发布要求。$UpstreamRef 为 $UpstreamVersion，本次发布应为 $target。"
}

function Test-ReleaseVersionGate {
    if ((Get-NextPatchVersion -Version 'v1.2.99') -cne 'v1.3.0') {
        throw '发布版本门禁自测失败，补丁版本 99 进位错误。'
    }
    $base = 'v1.2.3'
    $next = 'v1.2.4'
    $skip = 'v1.2.5'
    # 场景、领先、落后、有改动、HEAD、工作区、正式检查目标、升版目标。$null 表示拒绝。
    $cases = @(
        @('无待发布改动', 0, 0, $false, $base, $base, $base, $base)
        @('仅工作区改动', 0, 0, $true,  $base, $base, $null, $next)
        @('普通提交',     1, 0, $false, $base, $base, $null, $next)
        @('升版未提交',   1, 0, $true,  $base, $next, $next, $next)
        @('发布后重试',   2, 0, $false, $next, $next, $next, $next)
        @('工作区跳版',   2, 0, $true,  $next, $skip, $null, $null)
        @('已提交跳版',   2, 0, $false, $skip, $skip, $null, $null)
        @('回退已升版本', 2, 0, $true,  $next, $base, $null, $null)
        @('分支落后',     0, 1, $false, $base, $base, $null, $null)
        @('落后且有改动', 0, 1, $true,  $base, $next, $null, $null)
        @('分叉且有改动', 1, 1, $true,  $base, $next, $null, $null)
    )
    foreach ($case in $cases) {
        $name, $ahead, $behind, $dirty, $head, $current, $checkTarget, $bumpTarget = $case
        foreach ($allowBump in $false, $true) {
            $expected = if ($allowBump) { $bumpTarget } else { $checkTarget }
            try {
                $actual = Get-ReleaseTargetVersion -Ahead $ahead -Behind $behind -HasChanges $dirty `
                    -HeadVersion $head -CurrentVersion $current -UpstreamVersion $base `
                    -UpstreamRef 'origin/main' -AllowBump:$allowBump
            }
            catch {
                if ($null -eq $expected) { continue }
                throw "发布版本门禁自测失败（$name，升版=$allowBump）：$_"
            }
            if ($null -eq $expected -or $actual -cne $expected) {
                throw "发布版本门禁自测失败（$name，升版=$allowBump），意外得到 $actual。"
            }
        }
    }
}

function Assert-ReleaseStaging {
    param(
        [bool]$HasStaged,
        [bool]$HasUnstaged,
        [switch]$Review,
        [switch]$Bump
    )

    if ($Review -or -not $HasUnstaged) { return }
    if (-not $Bump) {
        throw '最终检查发现未暂存改动。请先核对并暂存待发布改动，或使用 -Review 进行只读审查。'
    }
    if ($HasStaged) {
        throw '检测到已暂存和未暂存改动同时存在。请先统一暂存全部改动，或取消暂存后重试。'
    }
}

function Assert-RepositoryState {
    param([switch]$Review, [switch]$Bump)

    [array]$stagedPaths = @(Invoke-GitLines `
            -Description '已暂存文件列表' `
            -Arguments @('diff', '--cached', '--name-only', '--diff-filter=ACDMRTUXB'))
    [array]$unstagedPaths = @(Invoke-GitLines `
            -Description '未暂存文件列表' `
            -Arguments @('diff', '--name-only', '--diff-filter=ACDMRTUXB'))
    Assert-ReleaseStaging -HasStaged ($stagedPaths.Count -gt 0) `
        -HasUnstaged ($unstagedPaths.Count -gt 0) -Review:$Review -Bump:$Bump

    [array]$conflicts = @(
        @(Invoke-GitLines `
                -Description '工作树冲突' `
                -Arguments @('diff', '--name-only', '--diff-filter=U')) +
        @(Invoke-GitLines `
                -Description '暂存区冲突' `
                -Arguments @('diff', '--cached', '--name-only', '--diff-filter=U'))
    )
    if ($conflicts.Count -gt 0) {
        throw "存在尚未解决的 Git 冲突：$($conflicts -join ', ')"
    }

    [array]$untracked = @(Invoke-GitLines `
            -Description '未跟踪文件列表' `
            -Arguments @('ls-files', '--others', '--exclude-standard'))
    if ($untracked.Count -gt 0) {
        throw "存在未跟踪文件，请纳入 Git 跟踪或清理后重试：$($untracked -join ', ')"
    }

    [array]$indexFlags = @(Invoke-GitLines `
            -Description '暂存区标志' `
            -Arguments @('ls-files', '-v', '--'))
    [array]$abnormalIndexFlags = @(
        $indexFlags | Where-Object { $_ -cnotmatch '^H ' }
    )
    if ($abnormalIndexFlags.Count -gt 0) {
        throw (
            '仓库中存在 assume-unchanged、skip-worktree 或异常索引状态。' +
            '请先恢复所有文件的普通 Git 跟踪状态。'
        )
    }
}

function Restore-VersionContent {
    param(
        [Parameter(Mandatory)][IO.Stream]$Stream,
        [Parameter(Mandatory)][byte[]]$Before,
        [Parameter(Mandatory)][byte[]]$Updated
    )

    # 文件可能已由编辑器重新保存。只撤销本次升版写入的内容。
    $reader = [IO.BinaryReader]::new($Stream, [Text.Encoding]::UTF8, $true)
    try {
        $current = [Convert]::ToBase64String($reader.ReadBytes($Stream.Length))
    }
    finally {
        $reader.Dispose()
    }
    if ($current -ceq [Convert]::ToBase64String($Before)) { return }
    if ($current -cne [Convert]::ToBase64String($Updated)) {
        throw '文件内容已变化，已保留现有内容。'
    }
    $Stream.Position = 0
    $Stream.Write($Before, 0, $Before.Length)
    $Stream.SetLength($Before.Length)
}

function Test-ReleaseSafeguards {
    Assert-ReleaseStaging -HasStaged $true -HasUnstaged $false
    Assert-ReleaseStaging -HasStaged $false -HasUnstaged $true -Bump
    Assert-ReleaseStaging -HasStaged $true -HasUnstaged $true -Review
    foreach ($staged in $false, $true) {
        try {
            Assert-ReleaseStaging -HasStaged $staged -HasUnstaged $true
        }
        catch {
            if ($_.Exception.Message -like '最终检查发现未暂存改动*') { continue }
            throw
        }
        throw '最终检查误接受了未暂存改动。'
    }

    # 只用内存模拟版本文件，审查模式不写入磁盘。
    $before = [Text.Encoding]::UTF8.GetBytes('v1.0.9')
    $updated = [Text.Encoding]::UTF8.GetBytes('v1.0.10')
    foreach ($content in 'v1.0.9', 'v1.0.10', 'v1.0.10 edited') {
        $stream = [IO.MemoryStream]::new([Text.Encoding]::UTF8.GetBytes($content))
        try {
            $edited = $content -eq 'v1.0.10 edited'
            $refused = $false
            try {
                Restore-VersionContent -Stream $stream -Before $before -Updated $updated
            }
            catch {
                if ($_.Exception.Message -notlike '文件内容已变化*') { throw }
                $refused = $true
            }
            $expected = if ($edited) { $content } else { 'v1.0.9' }
            if ($refused -ne $edited -or [Text.Encoding]::UTF8.GetString($stream.ToArray()) -cne $expected) {
                throw "版本文件回滚自测失败：$content"
            }
        }
        finally {
            $stream.Dispose()
        }
    }
}

function Get-GitBashPath {
    $gitCommand = Get-Command git
    $candidates = @(
        (Join-Path (Split-Path $gitCommand.Source -Parent) '..\bin\bash.exe')
        (Join-Path $env:ProgramFiles 'Git\bin\bash.exe')
    )
    $gitBash = $candidates |
        Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } |
        Select-Object -First 1
    if (-not $gitBash) {
        throw '未找到 Git for Windows 自带的 bash.exe。'
    }
    return $gitBash
}

function Invoke-ReleaseChecks {
    param(
        [Parameter(Mandatory)][string]$GitBash,
        [Parameter(Mandatory)][string]$BashRepoRoot,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$ShellScripts,
        [Parameter(Mandatory)][string]$SensitivePattern
    )

    Write-Info '运行发布版本、暂存与回滚自测'
    Test-ReleaseVersionGate
    Test-ReleaseSafeguards

    if ($ShellScripts.Count -gt 0) {
        Invoke-Native -Name '运行 ShellCheck warning 级检查' -Command {
            & shellcheck --severity=warning @ShellScripts
        }
    }

    $quotedBashRoot = "'" + $BashRepoRoot.Replace("'", "'\''") + "'"
    $bashCommand = (
        "cd $quotedBashRoot && " +
        'for file in vpsbox.sh tests/*.sh; do bash -n "$file" || exit 1; done'
    )
    Invoke-Native -Name '使用本地 Git Bash 运行 Bash 语法检查' -Command {
        & $GitBash -lc $bashCommand
    }

    Invoke-Native -Name '检查未暂存 Git 差异格式' -Command {
        & git diff --check
    }
    Invoke-Native -Name '检查已暂存 Git 差异格式' -Command {
        & git diff --cached --check
    }

    & git grep -q -I -E $SensitivePattern -- .
    $grepExitCode = $LASTEXITCODE
    if ($grepExitCode -eq 0) {
        throw '检测到疑似私钥或 GitHub Token，请先检查。'
    }
    if ($grepExitCode -ne 1) {
        throw "敏感信息检查执行失败，退出码：$grepExitCode"
    }
    $global:LASTEXITCODE = 0
}

$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$scriptPath = Join-Path $repoRoot 'vpsbox.sh'
$readmePath = Join-Path $repoRoot 'README.md'
$testsPath = Join-Path $repoRoot 'tests'
$selfRelativePath = 'tools/release.ps1'
$sensitivePattern =
    'BEGIN ((OPENSSH|RSA|EC|DSA|ENCRYPTED) )?PRIVATE KEY|gh[pousr]_[A-Za-z0-9_]{20,}|github_pat_[A-Za-z0-9_]{20,}'

if ($Bump -and $Review) {
    throw '-Bump 与 -Review 不能同时使用。'
}

if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf) -or
    -not (Test-Path -LiteralPath $readmePath -PathType Leaf) -or
    -not (Test-Path -LiteralPath $testsPath -PathType Container)) {
    throw '仓库结构不完整，找不到 vpsbox.sh、README.md 或 tests 目录。'
}

Push-Location $repoRoot
try {
    foreach ($commandName in 'git', 'shellcheck') {
        if (-not (Get-Command $commandName -ErrorAction SilentlyContinue)) {
            throw "未找到依赖：$commandName"
        }
    }

    [array]$selfTracked = @(Invoke-GitLines `
            -Description "$selfRelativePath 跟踪状态" `
            -Arguments @('ls-files', '--error-unmatch', '--', $selfRelativePath))
    if ($selfTracked.Count -ne 1 -or $selfTracked[0] -cne $selfRelativePath) {
        throw "$selfRelativePath 必须是当前仓库正常跟踪的文件。"
    }

    Assert-RepositoryState -Review:$Review -Bump:$Bump
    [array]$workingTreeChanges = @(Invoke-GitLines `
            -Description '工作区状态' `
            -Arguments @('status', '--porcelain=v1', '--untracked-files=all'))
    $statusBeforeChecks = $workingTreeChanges -join "`n"

    [byte[]]$scriptBytesBeforeChecks = [IO.File]::ReadAllBytes($scriptPath)
    [byte[]]$readmeBytesBeforeChecks = [IO.File]::ReadAllBytes($readmePath)
    $encoding = [Text.UTF8Encoding]::new($false)
    $scriptText = $encoding.GetString($scriptBytesBeforeChecks)
    $readmeText = $encoding.GetString($readmeBytesBeforeChecks)
    $currentVersion = Get-VersionFromText -Text $scriptText
    $currentReadmeVersion = Get-ReadmeVersionFromText -Text $readmeText
    if ($currentReadmeVersion -cne $currentVersion) {
        throw "当前版本不一致：vpsbox.sh 为 $currentVersion，README.md 为 $currentReadmeVersion。"
    }

    $headVersion = Get-HeadVersion
    $hasChanges = $workingTreeChanges.Count -gt 0
    if ($Review) {
        $expectedVersion = Get-NextPatchVersion -Version $headVersion
        if ($currentVersion -notin $headVersion, $expectedVersion) {
            throw "当前版本 $currentVersion 既不等于 HEAD 的 $headVersion，也不是下一版本 $expectedVersion。"
        }
    }
    else {
        $upstream = Get-LocalUpstream
        $aheadBehind = Get-GitAheadBehind -UpstreamCommit $upstream.Commit
        $upstreamVersion = Get-VersionFromGitCommit -Commit $upstream.Commit
        $expectedVersion = Get-ReleaseTargetVersion `
            -Ahead $aheadBehind.Ahead `
            -Behind $aheadBehind.Behind `
            -HasChanges $hasChanges `
            -HeadVersion $headVersion `
            -CurrentVersion $currentVersion `
            -UpstreamVersion $upstreamVersion `
            -UpstreamRef $upstream.Ref `
            -AllowBump:$Bump
    }
    $needsBump = $Bump -and $currentVersion -cne $expectedVersion

    $gitBash = Get-GitBashPath
    $bashRepoRoot = $repoRoot.Replace('\', '/')
    # 实际改号时只对改号后的主脚本运行 ShellCheck，失败仍走版本文件回滚。
    [string[]]$shellScripts = @(
        if (-not $needsBump) { $scriptPath }
        Get-ChildItem -LiteralPath $testsPath -Filter '*.sh' -File |
            Sort-Object FullName | ForEach-Object FullName
    )
    Invoke-ReleaseChecks `
        -GitBash $gitBash `
        -BashRepoRoot $bashRepoRoot `
        -ShellScripts $shellScripts `
        -SensitivePattern $sensitivePattern

    [array]$statusAfterChecks = @(Invoke-GitLines `
            -Description '检查后的工作区状态' `
            -Arguments @('status', '--porcelain=v1', '--untracked-files=all'))
    if (($statusAfterChecks -join "`n") -cne $statusBeforeChecks) {
        throw '静态检查期间 Git 状态发生变化，请确认没有其他进程正在修改仓库后重试。'
    }

    [byte[]]$scriptBytesAfterChecks = [IO.File]::ReadAllBytes($scriptPath)
    [byte[]]$readmeBytesAfterChecks = [IO.File]::ReadAllBytes($readmePath)
    if ([Convert]::ToBase64String($scriptBytesAfterChecks) -cne
            [Convert]::ToBase64String($scriptBytesBeforeChecks) -or
        [Convert]::ToBase64String($readmeBytesAfterChecks) -cne
            [Convert]::ToBase64String($readmeBytesBeforeChecks)) {
        throw '静态检查期间版本文件发生变化，请重试。'
    }

    if ($needsBump) {
        $updatedScriptText = [regex]::Replace(
            $scriptText,
            '(?m)^VPSBOX_VERSION="[^\"]+"\r?$',
            "VPSBOX_VERSION=`"$expectedVersion`""
        )
        $updatedReadmeText = Set-ReadmeVersionInText `
            -Text $readmeText `
            -Version $expectedVersion
        [byte[]]$updatedScriptBytes = $encoding.GetBytes($updatedScriptText)
        [byte[]]$updatedReadmeBytes = $encoding.GetBytes($updatedReadmeText)
        $versionFiles = @(
            @{ Path = $scriptPath; Before = $scriptBytesBeforeChecks; Updated = $updatedScriptBytes }
            @{ Path = $readmePath; Before = $readmeBytesBeforeChecks; Updated = $updatedReadmeBytes }
        )
        $attempted = @()
        try {
            foreach ($file in $versionFiles) {
                $attempted += $file
                [IO.File]::WriteAllBytes($file.Path, $file.Updated)
            }

            $currentVersion = Get-VersionFromText -Text (
                $encoding.GetString([IO.File]::ReadAllBytes($scriptPath))
            )
            $currentReadmeVersion = Get-ReadmeVersionFromText -Text (
                $encoding.GetString([IO.File]::ReadAllBytes($readmePath))
            )
            if ($currentVersion -cne $expectedVersion -or
                $currentReadmeVersion -cne $expectedVersion) {
                throw (
                    "改号后的版本不正确：预期 $expectedVersion，vpsbox.sh 为 " +
                    "$currentVersion，README.md 为 $currentReadmeVersion。"
                )
            }

            Invoke-Native -Name '复验改号后的 vpsbox.sh ShellCheck' -Command {
                & shellcheck --severity=warning $scriptPath
            }
            $quotedBashRoot = "'" + $bashRepoRoot.Replace("'", "'\''") + "'"
            $postBumpCommand = "cd $quotedBashRoot && bash -n vpsbox.sh"
            Invoke-Native -Name '复验改号后的 vpsbox.sh Bash 语法' -Command {
                & $gitBash -lc $postBumpCommand
            }
            Invoke-Native -Name '复验改号后的版本文件差异格式' -Command {
                & git diff --check -- vpsbox.sh README.md
            }

            if ([Convert]::ToBase64String([IO.File]::ReadAllBytes($scriptPath)) -cne
                    [Convert]::ToBase64String($updatedScriptBytes) -or
                [Convert]::ToBase64String([IO.File]::ReadAllBytes($readmePath)) -cne
                    [Convert]::ToBase64String($updatedReadmeBytes)) {
                throw '改号后的版本文件在复验期间发生变化。'
            }
        }
        catch {
            $bumpError = $_
            $restoreErrors = @()
            foreach ($file in $attempted) {
                try {
                    # 在同一个独占句柄内完成比对和恢复，避免检查后覆盖其他进程的写入。
                    $stream = [IO.File]::Open($file.Path, 'Open', 'ReadWrite', 'None')
                    try {
                        Restore-VersionContent -Stream $stream -Before $file.Before -Updated $file.Updated
                    }
                    finally {
                        $stream.Dispose()
                    }
                }
                catch {
                    $restoreErrors += "$([IO.Path]::GetFileName($file.Path))：$($_.Exception.Message)"
                }
            }
            if ($restoreErrors.Count -gt 0) {
                throw (
                    "版本文件未完整恢复：$($restoreErrors -join '；')" +
                    "请手动核对 vpsbox.sh 和 README.md 的版本再重试。原错误：$($bumpError.Exception.Message)"
                )
            }
            Write-Info "改号或复验失败，已恢复 vpsbox.sh 与 README.md：$headVersion"
            throw $bumpError
        }
    }

    if ($Bump) {
        if ($needsBump) {
            Write-Info "版本已同步更新：$headVersion -> $currentVersion"
        }
        elseif (-not $hasChanges -and $aheadBehind.Ahead -eq 0) {
            Write-Info "HEAD 与本地 upstream $($upstream.Ref) 一致，没有待发布改动，未升版。"
        }
        elseif ($currentVersion -ceq $headVersion) {
            Write-Info "HEAD 已包含待发布版本 $currentVersion，未重复升版。"
        }
        else {
            Write-Info "工作区已是待发布版本 $currentVersion，未重复升版。"
        }
        Write-Info "升版检查通过，当前版本：$currentVersion"
        if ($needsBump -or $hasChanges) {
            Write-Info '请统一暂存所有待发布改动后，再运行 .\tools\release.ps1 做最终检查。'
        }
    }
    elseif ($Review) {
        Write-Info "开发审查静态检查全部通过，当前版本：$currentVersion"
        Write-Info '审查模式没有要求待发布改动提前递增版本。'
    }
    else {
        Write-Info "发布前静态检查全部通过，当前版本：$currentVersion"
    }
    Write-Info '严格发布验收需在 Linux/WSL 中单独运行：VPSBOX_TEST_STRICT=1 bash tests/run.sh'
    Write-Info '本脚本没有执行提交或推送。'
}
finally {
    Pop-Location
}
