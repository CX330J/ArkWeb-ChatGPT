# Windows 侧编译 mihomo 为 OHOS musl 目标
#
# 本脚本解决的核心问题：
#   Go 的外部链接器调用（clang.exe）需要正确的 --target/--sysroot，
#   但 Go 对 CGO_LDFLAGS 有白名单校验，不允许随意传参。
#   官方通道是 -ldflags "-extldflags '...'"。
#
#   同时 NDK 路径含空格（DevEco Studio），Go 会按空格切分 CC，
#   所以所有路径都用 8.3 短路径。

param(
  [ValidateSet('arm64-v8a', 'x86_64')]
  [string]$Architecture = 'arm64-v8a',
  [switch]$SkipPublish
)

$ErrorActionPreference = 'Stop'

$PROJECT = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$targets = @{
  'arm64-v8a' = @{ GoArch = 'arm64'; ClangTarget = 'aarch64-linux-ohos'; ElfMachine = 183 }
  'x86_64' = @{ GoArch = 'amd64'; ClangTarget = 'x86_64-linux-ohos'; ElfMachine = 62 }
}
$target = $targets[$Architecture]
if ([string]::IsNullOrWhiteSpace($env:OHOS_GO_HOME) -or
    [string]::IsNullOrWhiteSpace($env:MIHOMO_SOURCE_DIR)) {
  throw '请设置 OHOS_GO_HOME（OHOS Go 工具链目录）和 MIHOMO_SOURCE_DIR（Mihomo 源码目录）。'
}
$GO = Join-Path $env:OHOS_GO_HOME 'bin/go.exe'
$BUILD = Join-Path $PROJECT ".local-build/mihomo-$Architecture"
if (!(Test-Path -LiteralPath (Join-Path $env:MIHOMO_SOURCE_DIR 'go.mod'))) {
  throw 'MIHOMO_SOURCE_DIR 必须指向含 go.mod 的 Mihomo 源码目录。'
}
$sourcePath = (Resolve-Path -LiteralPath $env:MIHOMO_SOURCE_DIR).ProviderPath.TrimEnd([char[]]'\/')
$buildPath = [System.IO.Path]::GetFullPath($BUILD).TrimEnd([char[]]'\/')
if ($sourcePath.Equals($buildPath, [System.StringComparison]::OrdinalIgnoreCase) -or
    $buildPath.StartsWith("$sourcePath\", [System.StringComparison]::OrdinalIgnoreCase) -or
    $sourcePath.StartsWith("$buildPath\", [System.StringComparison]::OrdinalIgnoreCase)) {
  throw 'MIHOMO_SOURCE_DIR 与构建目录不得相同或相互包含。'
}
New-Item -ItemType Directory -Force -Path $BUILD | Out-Null
$binaryPath = Join-Path $BUILD 'libmihomo_core.so'
$headerPath = Join-Path $BUILD 'libmihomo_core.h'
foreach ($generatedPath in @($binaryPath, $headerPath)) {
  if (Test-Path -LiteralPath $generatedPath) {
    Remove-Item -LiteralPath $generatedPath -Force
  }
}
Get-ChildItem -LiteralPath $sourcePath -Force |
  Where-Object { $_.Name -notin @('.git', 'libmihomo_core.so', 'libmihomo_core.h') } |
  Copy-Item -Destination $BUILD -Recurse -Force
Get-ChildItem -LiteralPath $BUILD -Recurse -File |
  ForEach-Object { $_.IsReadOnly = $false }
Copy-Item (Join-Path $PSScriptRoot 'cshared_main.go') $BUILD
Copy-Item (Join-Path $PSScriptRoot 'subscription.go') $BUILD
# Patch the private source copy. Browser forwarding must cover the same
# cellular chain that succeeds under an 8.5 s controller delay budget.
& python (Join-Path $PSScriptRoot 'patch_forward_timeout.py') $BUILD
if ($LASTEXITCODE -ne 0) { throw 'TCP forwarding timeout patch failed.' }
& python (Join-Path $PSScriptRoot 'patch_chain_timing.py') $BUILD
if ($LASTEXITCODE -ne 0) { throw 'Chained connection timing patch failed.' }
& python (Join-Path $PSScriptRoot 'patch_listener_cleanup.py') $BUILD
if ($LASTEXITCODE -ne 0) { throw 'Listener cleanup patch failed.' }
# PUT /configs in embed mode, routed through the lifecycleMu-guarded applier.
& python (Join-Path $PSScriptRoot 'patch_embed_config_update.py') $BUILD
if ($LASTEXITCODE -ne 0) { throw 'Embedded controller config update patch failed.' }
& python (Join-Path $PSScriptRoot 'patch_route_lifecycle.py') $BUILD
if ($LASTEXITCODE -ne 0) { throw 'Route lifecycle patch failed.' }
Copy-Item (Join-Path $PSScriptRoot 'route_stop.go') (Join-Path $BUILD 'hub/route/stop_embed.go')

$sdkRoot = $env:DEVECO_SDK_HOME
if ([string]::IsNullOrWhiteSpace($sdkRoot)) {
  throw '请先设置 DEVECO_SDK_HOME，指向 DevEco Studio 的 sdk 目录。'
}
$nativeRoot = Join-Path $sdkRoot 'default/openharmony/native'
$fso = New-Object -ComObject Scripting.FileSystemObject
$CC      = $fso.GetFile((Join-Path $nativeRoot 'llvm/bin/clang.exe')).ShortPath
$CXX     = $fso.GetFile((Join-Path $nativeRoot 'llvm/bin/clang++.exe')).ShortPath
$LDLLD   = $fso.GetFile((Join-Path $nativeRoot 'llvm/bin/ld.lld.exe')).ShortPath
$SYSROOT = $fso.GetFolder((Join-Path $nativeRoot 'sysroot')).ShortPath

Write-Output "CC: $CC"
Write-Output "SYSROOT: $SYSROOT"
Write-Output "Architecture: $Architecture"
Write-Output "BUILD: $BUILD"

$env:GOROOT = [System.IO.Path]::GetFullPath($env:OHOS_GO_HOME)
$env:GOOS = 'openharmony'
$env:GOARCH = $target.GoArch
if ($Architecture -eq 'x86_64') { $env:GOAMD64 = 'v1' }
$env:CGO_ENABLED = '1'
$env:GOTOOLCHAIN = 'local'
$env:GOENV = 'off'
$env:GOTELEMETRY = 'off'
$env:GOPROXY = 'off'
$env:GONOPROXY = 'none'
$env:GONOSUMDB = 'none'
$env:GOPRIVATE = ''
$env:GOSUMDB = 'off'
$env:GOFLAGS = '-trimpath -mod=readonly -buildvcs=false'
$env:CC = $CC
$env:CXX = $CXX
$base = "--target=$($target.ClangTarget) --sysroot=$SYSROOT"
$env:CGO_CFLAGS = "$base -ftls-model=global-dynamic"
$env:CGO_CPPFLAGS = $env:CGO_CFLAGS
$env:CGO_CXXFLAGS = $env:CGO_CFLAGS
$env:CGO_LDFLAGS = ""
$env:TMP = Join-Path $PROJECT ".local-build/gotmp-$Architecture"
$env:TEMP = $env:TMP
$env:GOTMPDIR = $env:TMP
New-Item -ItemType Directory -Force -Path $env:TMP | Out-Null

$supportedTargets = & $GO tool dist list
if ($LASTEXITCODE -ne 0 -or "openharmony/$($target.GoArch)" -notin $supportedTargets) {
  throw "OHOS_GO_HOME 的 Go 不支持 openharmony/$($target.GoArch)。"
}

# 构造 -extldflags
$extld = "-fuse-ld=$LDLLD $base"
Write-Output "extldflags: $extld"

# Go 的 -ldflags 参数在 PowerShell 里容易因引号嵌套出错，
# 这里用数组形式逐个参数传递，避免 shell 解析问题。
$ldflagsValue = "-s -w -buildid= -X github.com/metacubex/mihomo/constant.Version=v1.19.34-muse-cellular -extldflags `"$extld`""

Push-Location $BUILD
try {
  Write-Output ""
  Write-Output "=== 编译 ==="
  $args1 = @('build', '-p', '4', '-buildmode=c-shared', '-ldflags', $ldflagsValue, '-o', $binaryPath, '.')
  $out = & $GO @args1 2>&1
  $goExitCode = $LASTEXITCODE
  $out | Select-Object -Last 25
  if ($goExitCode -ne 0) {
    throw "内核编译失败，Go 退出码：$goExitCode"
  }
  if (!(Test-Path -LiteralPath $binaryPath -PathType Leaf)) {
    throw 'Go 未生成 libmihomo_core.so。'
  }
  $elf = New-Object byte[] 20
  $stream = [System.IO.File]::OpenRead($binaryPath)
  try {
    $bytesRead = $stream.Read($elf, 0, $elf.Length)
  } finally {
    $stream.Dispose()
  }
  if ($bytesRead -ne 20 -or
      $elf[0] -ne 0x7f -or $elf[1] -ne 0x45 -or $elf[2] -ne 0x4c -or $elf[3] -ne 0x46 -or
      $elf[4] -ne 2 -or $elf[5] -ne 1 -or
      [System.BitConverter]::ToUInt16($elf, 16) -ne 3 -or
      [System.BitConverter]::ToUInt16($elf, 18) -ne $target.ElfMachine) {
    throw "产物不是目标 $Architecture 的 ELF64 共享库。"
  }
  $f = Get-Item -LiteralPath $binaryPath
  if (!$SkipPublish) {
    $publishDirectory = Join-Path $PROJECT "entry/libs/$Architecture"
    New-Item -ItemType Directory -Force -Path $publishDirectory | Out-Null
    Copy-Item -LiteralPath $binaryPath -Destination (Join-Path $publishDirectory 'libmihomo_core.so') -Force
  }
  Write-Output ("✅ 编译成功 ($Architecture): " + [math]::Round($f.Length/1MB,2) + " MB")
  Write-Output "产物: $binaryPath"
  if ($SkipPublish) { Write-Output 'SkipPublish: 已跳过 entry/libs 发布。' }
} finally {
  Pop-Location
}
