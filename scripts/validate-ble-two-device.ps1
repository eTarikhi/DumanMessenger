<#
.SYNOPSIS
    Runs the G2-C two-device BLE instrumentation test on two connected Android phones.

.DESCRIPTION
    Single-command runner for `G2cTwoDeviceInstrumentedTest` (increment 7B). It installs the debug
    and instrumentation APKs, grants only the runtime permissions that role and API level require,
    starts the peripheral role first, waits for a real readiness marker from its log stream, then
    starts the central role, and verifies the exact success markers emitted by the test source.

    What a PASS proves: bytes crossed a real BLE link in both directions and were reassembled
    exactly. It proves nothing about identity, authentication, encryption or replay protection.

    The runner never changes global device settings: it does not touch Location, Bluetooth, screen
    timeout, developer options or doze. It never runs `pm clear`, uninstall, `pm reset-permissions`,
    or any command against identity, Keystore, binding, peer, conversation or message storage.

.PARAMETER CentralSerial
    adb serial of the device that takes the GATT central (client) role. Default: the API 27 handset.

.PARAMETER PeripheralSerial
    adb serial of the device that takes the GATT peripheral (server) role.

.PARAMETER CentralModel / PeripheralModel
    Expected `ro.product.model` values. A mismatch fails the run unless -AllowModelMismatch.

.PARAMETER CentralApiLevel
    Expected `ro.build.version.sdk` for the central device. Default 27.

.PARAMETER AdbPath
    Path to adb.exe. Defaults to the first `adb` on PATH.

.PARAMETER AppApk / TestApk
    APK paths. Defaults resolve under mobile/app/build/app/outputs/apk/.

.PARAMETER OutputRoot
    Directory for timestamped run logs. Default: artifacts/ble-two-device (git-ignored).

.PARAMETER ReadinessTimeoutSeconds
    Bound for the peripheral readiness marker. Default 90.

.PARAMETER TestTimeoutSeconds
    Bound for a single instrumentation run. Default 300.

.PARAMETER SkipInstall
    Assume both APKs are already installed.

.PARAMETER AllowModelMismatch
    Continue even if the models do not match the expected pair.

.PARAMETER DryRun
    Print the exact adb commands that would run and exit 0 without touching any device.

.EXAMPLE
    .\scripts\validate-ble-two-device.ps1

.EXAMPLE
    .\scripts\validate-ble-two-device.ps1 -DryRun

.NOTES
    Exit codes: 0 = the two devices reported the exact expected markers (PASS).
                1 = any failure, including a missing marker, timeout, crash or disconnect.
#>
[CmdletBinding()]
param(
    [string]$CentralSerial = '5203ee08c035835d',
    [string]$PeripheralSerial = 'RF8M209BVXY',
    [string]$CentralModel = 'SM-G610F',
    [string]$PeripheralModel = 'SM-G970F',
    [int]$CentralApiLevel = 27,
    [string]$AdbPath,
    [string]$AppApk,
    [string]$TestApk,
    [string]$OutputRoot,
    [int]$ReadinessTimeoutSeconds = 90,
    [int]$TestTimeoutSeconds = 300,
    [switch]$SkipInstall,
    [switch]$AllowModelMismatch,
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------------------------
# Source of truth. Every name, argument and marker below is copied from the repository, not
# guessed: mobile/app/android/app/src/androidTest/kotlin/com/example/duman_messenger/g2c/
# G2cTwoDeviceInstrumentedTest.kt and mobile/app/android/app/build.gradle.kts.
# ---------------------------------------------------------------------------------------------
$script:AppPackage = 'com.example.duman_messenger'
$script:TestPackage = 'com.example.duman_messenger.test'          # default AGP testApplicationId
$script:RunnerClass = 'androidx.test.runner.AndroidJUnitRunner'   # testInstrumentationRunner
$script:TestClass = 'com.example.duman_messenger.g2c.G2cTwoDeviceInstrumentedTest'
$script:PeripheralMethod = 'peripheralServesAndExchangesFrames'
$script:CentralMethod = 'centralConnectsAndExchangesFrames'
$script:RoleArgument = 'g2cRole'                                  # ROLE_ARGUMENT
$script:RolePeripheral = 'peripheral'
$script:RoleCentral = 'central'
$script:LogTag = 'G2cTwoDevice'                                   # TAG, 12 characters
$script:LogcatFilter = $script:LogTag + ':I'
$script:SmallPayloadBytes = 5                                     # smallPayload(): "g2c-<p|c>"
$script:LargePayloadBytes = 512                                   # LARGE_PAYLOAD_BYTES
$script:LargeFrameBytes = 516                                     # 512 + 4-byte protocol header

# Readiness: the peripheral emits this immediately before G2cGattServer.start(). Advertising
# begins asynchronously a moment later, which the central absorbs with its own three 25 s
# discovery attempts. It is a real marker from the test's log stream, never a fixed sleep.
$script:PeripheralReadyPattern = 'role=peripheral phase=server-start'

# Exact markers required for PASS, per role. `frame=... direction=in ...` has no role prefix
# because both roles share awaitFrame(); each device's logcat is captured separately.
$script:PeripheralMarkers = @(
    'role=peripheral phase=server-start'
    'role=peripheral phase=subscribed authenticated=false'
    ('role=peripheral frame=small direction=out bytes=' + $script:SmallPayloadBytes)
    ('frame=small direction=in bytes=' + $script:SmallPayloadBytes + ' match=true')
    ('role=peripheral frame=large direction=out bytes=' + $script:LargePayloadBytes + ' frame_bytes=' + $script:LargeFrameBytes + ' fragmented=true')
    ('frame=large direction=in bytes=' + $script:LargePayloadBytes + ' match=true')
    'phase=peer-closed'
    'role=peripheral phase=teardown late_frames=0 send_refused=true'
    'role=peripheral RESULT=PASS inbound=2 authenticated=false'
)
$script:CentralMarkers = @(
    'role=central phase=candidate-found attempt=\d+'
    'role=central phase=connect'
    'role=central phase=service-ready authenticated=false'
    ('role=central frame=small direction=out bytes=' + $script:SmallPayloadBytes)
    ('frame=small direction=in bytes=' + $script:SmallPayloadBytes + ' match=true')
    ('role=central frame=large direction=out bytes=' + $script:LargePayloadBytes + ' frame_bytes=' + $script:LargeFrameBytes + ' fragmented=true')
    ('frame=large direction=in bytes=' + $script:LargePayloadBytes + ' match=true')
    'role=central phase=teardown late_frames=0 send_refused=true'
    'role=central RESULT=PASS inbound=2 authenticated=false'
)

# Instrumentation output that must never appear, and the one line that must.
$script:InstrumentationSuccessPattern = 'OK \(1 test\)'
$script:InstrumentationFailurePatterns = @(
    'FAILURES!!!'
    'INSTRUMENTATION_FAILED'
    'INSTRUMENTATION_ABORTED'
    'Process crashed'
    'java.lang.AssertionError'
    'junit.framework.AssertionFailedError'
    'Unable to find instrumentation'
    'does not match the target package'
)

# ---------------------------------------------------------------------------------------------
# Output directory. `artifacts/ble-two-device/*` is git-ignored (see .gitignore).
# ---------------------------------------------------------------------------------------------
$script:RepoRoot = Split-Path -Parent $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($OutputRoot)) {
    $OutputRoot = Join-Path $script:RepoRoot (Join-Path 'artifacts' 'ble-two-device')
}
$script:RunDir = $null
$script:LogFile = $null
$script:AdbExe = $null
$script:AppApkPath = $null
$script:TestApkPath = $null
$script:CentralSdk = 0
$script:PeripheralSdk = 0
$script:CentralLogcatPath = $null
$script:PeripheralLogcatPath = $null
$script:CentralStdOutPath = $null
$script:PeripheralStdOutPath = $null
$script:InstrumentationProcesses = @()
$script:GrantedPermissions = @()

# ---------------------------------------------------------------------------------------------
# Console + transcript helpers
# ---------------------------------------------------------------------------------------------
function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $stamp = (Get-Date).ToString('HH:mm:ss')
    $line = '[' + $stamp + '] ' + $Level.PadRight(5) + ' ' + $Message
    Write-Host $line
    if ($script:LogFile) { Add-Content -LiteralPath $script:LogFile -Value $line }
}

function Write-Step {
    param([string]$Message)
    Write-Log -Message $Message -Level 'STEP'
}
function Write-Ok {
    param([string]$Message)
    Write-Log -Message $Message -Level 'OK'
}
function Write-Warn {
    param([string]$Message)
    Write-Log -Message $Message -Level 'WARN'
}

function New-RunFailure {
    param([string]$Message)
    # A single failure type keeps the catch block unambiguous.
    $exception = New-Object System.InvalidOperationException($Message)
    return $exception
}

# ---------------------------------------------------------------------------------------------
# adb plumbing
# ---------------------------------------------------------------------------------------------
function ConvertTo-ArgumentString {
    param([string[]]$Arguments)
    $parts = @()
    foreach ($argument in $Arguments) {
        if ($argument -match '[\s"]') {
            $parts += '"' + ($argument -replace '"', '\"') + '"'
        }
        else {
            $parts += $argument
        }
    }
    return ($parts -join ' ')
}

function Invoke-Adb {
    param(
        [string[]]$Arguments,
        [switch]$AllowFailure,
        [string]$Description
    )
    $argumentString = ConvertTo-ArgumentString -Arguments $Arguments
    if ($DryRun) {
        Write-Host ('[dry-run] adb ' + $argumentString)
        return [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
    }
    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = $script:AdbExe
    $info.Arguments = $argumentString
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true

    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $info
    [void]$process.Start()
    # Read both pipes concurrently: a long `dumpsys package` must not block on a full pipe.
    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
    $stderrTask = $process.StandardError.ReadToEndAsync()
    $process.WaitForExit()
    $result = [pscustomobject]@{
        ExitCode = $process.ExitCode
        StdOut   = $stdoutTask.Result
        StdErr   = $stderrTask.Result
    }
    $process.Dispose()

    if (-not $AllowFailure -and $result.ExitCode -ne 0) {
        $what = if ($Description) { $Description } else { 'adb ' + $argumentString }
        throw (New-RunFailure ($what + ' failed with exit code ' + $result.ExitCode + ': ' +
            ($result.StdErr + $result.StdOut).Trim()))
    }
    return $result
}

function Get-AdbDevices {
    $result = Invoke-Adb -Arguments @('devices') -Description 'adb devices'
    $devices = @()
    foreach ($line in ($result.StdOut -split "`r?`n")) {
        if ($line -match '^\s*$') { continue }
        if ($line -match '^List of devices') { continue }
        if ($line -match '^\s*\*\s') { continue }
        $fields = $line -split '\s+'
        if ($fields.Count -lt 2) { continue }
        $devices += [pscustomobject]@{ Serial = $fields[0]; State = $fields[1] }
    }
    return $devices
}

function Get-DeviceProperty {
    param([string]$Serial, [string]$Property)
    $result = Invoke-Adb -Arguments @('-s', $Serial, 'shell', 'getprop', $Property) -AllowFailure
    if ($result.ExitCode -ne 0) { return $null }
    return $result.StdOut.Trim()
}

function Assert-Selection {
    param([string]$Serial, [string]$Role)
    if ([string]::IsNullOrWhiteSpace($Serial)) {
        throw (New-RunFailure ('No serial was provided for the ' + $Role + ' device.'))
    }
    $devices = @(Get-AdbDevices)

    $duplicates = @($devices | Group-Object -Property Serial | Where-Object { $_.Count -gt 1 })
    if ($duplicates.Count -gt 0) {
        throw (New-RunFailure ('adb listed the same serial more than once: ' +
            (($duplicates | ForEach-Object { $_.Name }) -join ', ') +
            '. Fix the device connection before running this test.'))
    }

    $match = @($devices | Where-Object { $_.Serial -eq $Serial })
    if ($match.Count -eq 0) {
        throw (New-RunFailure ('Device ' + $Serial + ' (' + $Role + ') is not listed by adb. ' +
            'Connected devices: ' + (($devices | ForEach-Object { $_.Serial + '=' + $_.State }) -join ', ')))
    }
    $state = $match[0].State
    if ($state -ne 'device') {
        $hint = switch ($state) {
            'unauthorized' { 'Unlock the phone and accept the USB debugging prompt.' }
            'offline' { 'Reconnect the USB cable or restart the adb server.' }
            default { 'The device is not usable by adb.' }
        }
        throw (New-RunFailure ('Device ' + $Serial + ' (' + $Role + ') is in state "' + $state + '". ' + $hint))
    }
}

function Assert-DeviceProfile {
    param([string]$Serial, [string]$Role, [string]$ExpectedModel, [int]$ExpectedApi)
    $model = Get-DeviceProperty -Serial $Serial -Property 'ro.product.model'
    $sdkText = Get-DeviceProperty -Serial $Serial -Property 'ro.build.version.sdk'
    $release = Get-DeviceProperty -Serial $Serial -Property 'ro.build.version.release'
    $manufacturer = Get-DeviceProperty -Serial $Serial -Property 'ro.product.manufacturer'

    if ([string]::IsNullOrWhiteSpace($sdkText) -or $sdkText -notmatch '^\d+$') {
        throw (New-RunFailure ('Could not read ro.build.version.sdk from ' + $Serial + ' (' + $Role + ').'))
    }
    $sdk = [int]$sdkText
    Write-Log ($Role + ' device ' + $Serial + ': ' + $manufacturer + ' ' + $model + ', Android ' +
        $release + ' / API ' + $sdk)

    if ($ExpectedModel -and $model -ne $ExpectedModel) {
        $message = 'Device ' + $Serial + ' (' + $Role + ') reports model "' + $model + '" but "' +
            $ExpectedModel + '" was expected.'
        if ($AllowModelMismatch) { Write-Warn ($message + ' Continuing because -AllowModelMismatch was set.') }
        else { throw (New-RunFailure ($message + ' Pass -AllowModelMismatch to override.')) }
    }

    if ($ExpectedApi -gt 0 -and $sdk -ne $ExpectedApi) {
        throw (New-RunFailure ('Device ' + $Serial + ' (' + $Role + ') reports API ' + $sdk +
            ' but API ' + $ExpectedApi + ' was expected for this role. The API 27 handset is the ' +
            'minimum-API device this test exists to validate; pass a different -CentralApiLevel ' +
            'only if the device matrix has deliberately changed.'))
    }
    if ($sdk -lt 23) {
        throw (New-RunFailure ('Device ' + $Serial + ' reports API ' + $sdk + '; this runner and the ' +
            'instrumentation test assume API 23 or newer for runtime permissions.'))
    }
    return $sdk
}

function Assert-BluetoothEnabled {
    param([string]$Serial, [string]$Role)
    $on = (Invoke-Adb -Arguments @('-s', $Serial, 'shell', 'settings', 'get', 'global', 'bluetooth_on') -AllowFailure).StdOut.Trim()
    if ($on -eq '1') {
        Write-Ok ($Role + ': Bluetooth is on.')
        return
    }
    if ($on -eq '0') {
        throw (New-RunFailure ('Bluetooth is off on ' + $Serial + ' (' + $Role + '). Turn Bluetooth ' +
            'on by hand; this runner does not change radio state.'))
    }
    # Older vendor builds may not expose the setting; fall back to the enable state in dumpsys.
    $dump = (Invoke-Adb -Arguments @('-s', $Serial, 'shell', 'dumpsys', 'bluetooth_manager') -AllowFailure).StdOut
    if ($dump -match 'enabled:\s*true') {
        Write-Ok ($Role + ': Bluetooth is on (from dumpsys).')
        return
    }
    if ($dump -match 'enabled:\s*false') {
        throw (New-RunFailure ('Bluetooth is off on ' + $Serial + ' (' + $Role + '). Turn Bluetooth on by hand.'))
    }
    Write-Warn ($Role + ': could not read the Bluetooth state from ' + $Serial +
        '. The test will fail with its own diagnostics if the radio is off.')
}

function Assert-LocationServices {
    param([string]$Serial, [int]$Sdk, [string]$Role)
    # G2cBleDiscovery on API 23..30 needs foreground Location permission *and* system Location
    # services; without them startScan() returns no results and reports nothing.
    if ($Role -ne 'central' -or $Sdk -lt 23 -or $Sdk -ge 31) { return }

    $mode = (Invoke-Adb -Arguments @('-s', $Serial, 'shell', 'settings', 'get', 'secure', 'location_mode') -AllowFailure).StdOut.Trim()
    if ($mode -match '^[123]$') {
        Write-Ok ($Role + ': Location services are enabled (location_mode=' + $mode + ').')
        return
    }
    if ($mode -eq '0') {
        throw (New-RunFailure ('Location services are OFF on the API ' + $Sdk + ' scanning device ' +
            $Serial + ' (location_mode=0). Android 6..11 only returns BLE scan results when Location ' +
            'services are on, and this runner will not change that global setting for you. ' +
            'Enable Location, then re-run.'))
    }

    # location_mode is not exposed everywhere; try the older provider list before giving up.
    $providers = (Invoke-Adb -Arguments @('-s', $Serial, 'shell', 'settings', 'get', 'secure', 'location_providers_allowed') -AllowFailure).StdOut.Trim()
    if ($providers -match 'gps|network') {
        Write-Ok ($Role + ': Location providers are allowed (' + $providers + ').')
        return
    }
    Write-Warn ('Could not read the Location state from ' + $Serial + ' (location_mode="' + $mode +
        '", providers="' + $providers + '"). The scan will report scan-empty if Location is off.')
}

function Get-DeclaredPermissions {
    param([string]$Serial)
    $dump = (Invoke-Adb -Arguments @('-s', $Serial, 'shell', 'dumpsys', 'package', $script:AppPackage) -AllowFailure).StdOut
    $declared = @()
    foreach ($match in [regex]::Matches($dump, 'android\.permission\.[A-Z_]+')) {
        if ($declared -notcontains $match.Value) { $declared += $match.Value }
    }
    return $declared
}

function Get-GrantedPermissions {
    param([string]$Serial)
    $dump = (Invoke-Adb -Arguments @('-s', $Serial, 'shell', 'dumpsys', 'package', $script:AppPackage) -AllowFailure).StdOut
    $granted = @()
    foreach ($match in [regex]::Matches($dump, '(android\.permission\.[A-Z_]+):\s*granted=true')) {
        $granted += $match.Groups[1].Value
    }
    return $granted
}

function Get-RequiredPermissions {
    param([string]$Role, [int]$Sdk)
    # Mirrors requiredPermissions() in G2cTwoDeviceInstrumentedTest.kt, which in turn mirrors the
    # operation-scoped mapping in G2cBleManager. The test itself never grants anything.
    if ($Sdk -lt 23) { return @() }
    if ($Sdk -ge 31) {
        if ($Role -eq 'peripheral') {
            return @('android.permission.BLUETOOTH_CONNECT', 'android.permission.BLUETOOTH_ADVERTISE')
        }
        return @('android.permission.BLUETOOTH_SCAN', 'android.permission.BLUETOOTH_CONNECT')
    }
    # API 23..30: BLUETOOTH/BLUETOOTH_ADMIN are install-time; only scanning needs a runtime grant.
    if ($Role -eq 'central') { return @('android.permission.ACCESS_FINE_LOCATION') }
    return @()
}

function Assert-Permissions {
    param([string]$Serial, [string]$Role, [int]$Sdk)
    $required = @(Get-RequiredPermissions -Role $Role -Sdk $Sdk)
    if ($required.Count -eq 0) {
        Write-Ok ($Role + ' (API ' + $Sdk + '): no runtime permission is required.')
        return
    }
    $declared = @(Get-DeclaredPermissions -Serial $Serial)
    if ($declared.Count -eq 0) {
        throw (New-RunFailure ('Could not read the declared permissions of ' + $script:AppPackage +
            ' on ' + $Serial + '. Is the app installed?'))
    }
    $granted = @(Get-GrantedPermissions -Serial $Serial)

    foreach ($permission in $required) {
        if ($declared -notcontains $permission) {
            throw (New-RunFailure ('The installed ' + $script:AppPackage + ' on ' + $Serial +
                ' does not declare ' + $permission + ', so it cannot be granted. Reinstall the ' +
                'debug APK built from this branch.'))
        }
        if ($granted -contains $permission) {
            Write-Ok ($Role + ': ' + $permission + ' is already granted.')
            continue
        }
        Write-Step ($Role + ': granting ' + $permission + ' on ' + $Serial)
        $grant = Invoke-Adb -Arguments @('-s', $Serial, 'shell', 'pm', 'grant', $script:AppPackage, $permission) -AllowFailure
        if ($grant.ExitCode -ne 0) {
            throw (New-RunFailure ('pm grant ' + $permission + ' failed on ' + $Serial + ': ' +
                ($grant.StdErr + $grant.StdOut).Trim()))
        }
        $script:GrantedPermissions += [pscustomobject]@{ Serial = $Serial; Permission = $permission }
    }
}

# ---------------------------------------------------------------------------------------------
# Installation
# ---------------------------------------------------------------------------------------------
function Resolve-Apk {
    param([string]$ExplicitPath, [string]$FileName, [string]$Label)
    if (-not [string]::IsNullOrWhiteSpace($ExplicitPath)) {
        if (-not (Test-Path -LiteralPath $ExplicitPath)) {
            throw (New-RunFailure ($Label + ' APK not found at ' + $ExplicitPath + '.'))
        }
        return (Resolve-Path -LiteralPath $ExplicitPath).Path
    }
    $preferred = Join-Path $script:RepoRoot (Join-Path 'mobile/app/build/app/outputs/apk' $Label)
    $candidate = Join-Path $preferred $FileName
    if (Test-Path -LiteralPath $candidate) { return (Resolve-Path -LiteralPath $candidate).Path }

    $searchRoot = Join-Path $script:RepoRoot 'mobile/app/build'
    if (Test-Path -LiteralPath $searchRoot) {
        $found = @(Get-ChildItem -LiteralPath $searchRoot -Recurse -Filter $FileName -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -notmatch 'intermediates' })
        if ($found.Count -eq 1) { return $found[0].FullName }
        if ($found.Count -gt 1) {
            $newest = $found | Sort-Object LastWriteTime -Descending | Select-Object -First 1
            Write-Warn ('Several ' + $FileName + ' files were found; using the newest: ' + $newest.FullName)
            return $newest.FullName
        }
    }
    throw (New-RunFailure ($Label + ' APK (' + $FileName + ') was not found under ' +
        (Join-Path $script:RepoRoot 'mobile/app/build') + '. Build it first with: ' +
        '.\gradlew.bat :app:assembleDebug :app:assembleDebugAndroidTest'))
}

function Install-Apks {
    param([string]$Serial, [string]$Role)
    Write-Step ($Role + ': installing ' + (Split-Path -Leaf $script:AppApkPath))
    # -r keeps application data; nothing here writes to identity, Keystore or peer storage.
    $app = Invoke-Adb -Arguments @('-s', $Serial, 'install', '-r', $script:AppApkPath) -AllowFailure
    if ($app.ExitCode -ne 0 -or ($app.StdOut + $app.StdErr) -match 'Failure') {
        throw (New-RunFailure ('Installing the app APK on ' + $Serial + ' failed: ' +
            ($app.StdOut + $app.StdErr).Trim()))
    }
    # -t is required for the test-only instrumentation APK.
    Write-Step ($Role + ': installing ' + (Split-Path -Leaf $script:TestApkPath))
    $test = Invoke-Adb -Arguments @('-s', $Serial, 'install', '-r', '-t', $script:TestApkPath) -AllowFailure
    if ($test.ExitCode -ne 0 -or ($test.StdOut + $test.StdErr) -match 'Failure') {
        throw (New-RunFailure ('Installing the instrumentation APK on ' + $Serial + ' failed: ' +
            ($test.StdOut + $test.StdErr).Trim()))
    }
    $installed = (Invoke-Adb -Arguments @('-s', $Serial, 'shell', 'pm', 'list', 'packages', $script:TestPackage) -AllowFailure).StdOut
    if ($installed -notmatch [regex]::Escape($script:TestPackage)) {
        throw (New-RunFailure ('The instrumentation package ' + $script:TestPackage +
            ' is not installed on ' + $Serial + ' after a successful install.'))
    }
    Write-Ok ($Role + ': both APKs installed.')
}

# ---------------------------------------------------------------------------------------------
# Instrumentation
# ---------------------------------------------------------------------------------------------
function Get-InstrumentAdbArguments {
    param([string]$Serial, [string]$Role, [string]$Method)
    $component = $script:TestPackage + '/' + $script:RunnerClass
    $testSelector = $script:TestClass + '#' + $Method
    return @(
        '-s', $Serial, 'shell', 'am', 'instrument', '-w',
        '-e', $script:RoleArgument, $Role,
        '-e', 'class', $testSelector,
        $component
    )
}

function Start-Instrumentation {
    param([string]$Serial, [string]$Role, [string]$Method)
    $arguments = Get-InstrumentAdbArguments -Serial $Serial -Role $Role -Method $Method
    $stdoutPath = Join-Path $script:RunDir ($Role + '-' + $Serial + '-stdout.txt')
    $stderrPath = Join-Path $script:RunDir ($Role + '-' + $Serial + '-stderr.txt')
    Write-Step ($Role + ': starting instrumentation on ' + $Serial)

    if ($DryRun) {
        Write-Host ('[dry-run] adb ' + (ConvertTo-ArgumentString -Arguments $arguments))
        return [pscustomobject]@{
            Role = $Role; Serial = $Serial; Process = $null
            StdOutPath = $stdoutPath; StdErrPath = $stderrPath; StartedAt = Get-Date
        }
    }

    # A single adb client process per role: bounded, killable, and its output is a real stream
    # on disk rather than a Start-Job buffer.
    $process = Start-Process -FilePath $script:AdbExe `
        -ArgumentList (ConvertTo-ArgumentString -Arguments $arguments) `
        -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath `
        -NoNewWindow -PassThru
    $script:InstrumentationProcesses += $process
    return [pscustomobject]@{
        Role = $Role; Serial = $Serial; Process = $process
        StdOutPath = $stdoutPath; StdErrPath = $stderrPath; StartedAt = Get-Date
    }
}

function Get-LogcatMarkers {
    param([string]$Serial)
    if ($DryRun) { return '' }
    $result = Invoke-Adb -Arguments @('-s', $Serial, 'shell', 'logcat', '-d', '-v', 'brief', '-s', $script:LogcatFilter) -AllowFailure
    if ($result.ExitCode -ne 0) { return '' }
    return $result.StdOut
}

function Assert-DeviceStillPresent {
    param([string]$Serial, [string]$Role)
    $state = (Invoke-Adb -Arguments @('-s', $Serial, 'get-state') -AllowFailure).StdOut.Trim()
    if ($state -ne 'device') {
        throw (New-RunFailure ('Device ' + $Serial + ' (' + $Role + ') is no longer in "device" ' +
            'state (adb reported "' + $state + '"). The run cannot be trusted as a result.'))
    }
}

function Wait-PeripheralReady {
    param([object]$Peripheral)
    Write-Step ('peripheral: waiting up to ' + $ReadinessTimeoutSeconds + ' s for "' + $script:PeripheralReadyPattern + '"')
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $nextLivenessCheck = 5
    while ($watch.Elapsed.TotalSeconds -lt $ReadinessTimeoutSeconds) {
        $process = $Peripheral.Process
        if ($null -ne $process) {
            $process.Refresh()
            if ($process.HasExited) {
                $tail = Get-FileTail -Path $Peripheral.StdOutPath -Lines 20
                throw (New-RunFailure ('The peripheral instrumentation exited before it reported ' +
                    'readiness (exit code ' + $process.ExitCode + '). Output tail: ' + $tail))
            }
        }
        $text = Get-LogcatMarkers -Serial $Peripheral.Serial
        if ([regex]::IsMatch($text, [regex]::Escape($script:PeripheralReadyPattern))) {
            Write-Ok ('peripheral: readiness marker observed after ' +
                [int]$watch.Elapsed.TotalSeconds + ' s')
            return
        }
        if ($text -match 'RESULT=INAPPLICABLE') {
            throw (New-RunFailure ('The peripheral reported INAPPLICABLE before advertising: ' +
                (Get-MatchingLine -Text $text -Pattern 'RESULT=INAPPLICABLE')))
        }
        if ($watch.Elapsed.TotalSeconds -ge $nextLivenessCheck) {
            Assert-DeviceStillPresent -Serial $Peripheral.Serial -Role 'peripheral'
            $nextLivenessCheck += 5
        }
        Start-Sleep -Milliseconds 400
    }
    throw (New-RunFailure ('The peripheral did not emit "' + $script:PeripheralReadyPattern +
        '" within ' + $ReadinessTimeoutSeconds + ' s. Last logcat: ' +
        (Get-MatchingLine -Text (Get-LogcatMarkers -Serial $Peripheral.Serial) -Pattern 'role=peripheral')))
}

function Wait-Instrumentation {
    param([object]$Run)
    $label = $Run.Role + ' (' + $Run.Serial + ')'
    Write-Step ($label + ': waiting up to ' + $TestTimeoutSeconds + ' s for instrumentation to finish')
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $nextLivenessCheck = 5
    while ($true) {
        $process = $Run.Process
        if ($null -eq $process) { return }
        $process.Refresh()
        if ($process.HasExited) {
            Write-Ok ($label + ': instrumentation finished with exit code ' + $process.ExitCode +
                ' after ' + [int]$watch.Elapsed.TotalSeconds + ' s')
            return
        }
        if ($watch.Elapsed.TotalSeconds -ge $TestTimeoutSeconds) {
            Write-Warn ($label + ': timed out; stopping the adb client for this run')
            Stop-InstrumentationProcess -Process $process
            throw (New-RunFailure ($label + ': instrumentation did not finish within ' +
                $TestTimeoutSeconds + ' s. It was stopped; see ' + $Run.StdOutPath))
        }
        if ($watch.Elapsed.TotalSeconds -ge $nextLivenessCheck) {
            Assert-DeviceStillPresent -Serial $Run.Serial -Role $Run.Role
            $nextLivenessCheck += 5
        }
        Start-Sleep -Milliseconds 300
    }
}

function Stop-InstrumentationProcess {
    param([System.Diagnostics.Process]$Process)
    if ($null -eq $Process) { return }
    try {
        $Process.Refresh()
        if (-not $Process.HasExited) {
            # Killing the adb *client* process never kills the app by itself; the device-side run
            # is ended only in the timeout path, below, after the failure has been recorded.
            $Process.Kill()
            [void]$Process.WaitForExit(5000)
        }
    }
    catch {
        Write-Warn ('Could not stop an adb client process: ' + $_.Exception.Message)
    }
}

function Get-FileTail {
    param([string]$Path, [int]$Lines = 10)
    if (-not (Test-Path -LiteralPath $Path)) { return '(no output)' }
    $content = @(Get-Content -LiteralPath $Path -ErrorAction SilentlyContinue)
    if ($content.Count -eq 0) { return '(no output)' }
    $start = [Math]::Max(0, $content.Count - $Lines)
    return (($content[$start..($content.Count - 1)]) -join ' ')
}

function Get-MatchingLine {
    param([string]$Text, [string]$Pattern)
    if ([string]::IsNullOrWhiteSpace($Text)) { return '(no log lines)' }
    $hits = @($Text -split "`r?`n" | Where-Object { $_ -match $Pattern })
    if ($hits.Count -eq 0) { return '(no matching log line)' }
    return (($hits | Select-Object -Last 3) -join ' | ')
}

# ---------------------------------------------------------------------------------------------
# Verdict
# ---------------------------------------------------------------------------------------------
function Test-RequiredMarkers {
    param([string]$Text, [string[]]$Patterns, [string]$Role, [System.Collections.ArrayList]$Checks)
    foreach ($pattern in $Patterns) {
        $found = [bool]([regex]::IsMatch($Text, $pattern))
        [void]$Checks.Add([pscustomobject]@{
                Role   = $Role
                Check  = 'marker ' + $pattern
                Passed = $found
            })
    }
}

function Test-InstrumentationOutput {
    param([string]$Text, [string]$Role, [System.Collections.ArrayList]$Checks)
    [void]$Checks.Add([pscustomobject]@{
            Role   = $Role
            Check  = 'instrumentation reports OK (1 test)'
            Passed = [bool]([regex]::IsMatch($Text, $script:InstrumentationSuccessPattern))
        })
    foreach ($pattern in $script:InstrumentationFailurePatterns) {
        [void]$Checks.Add([pscustomobject]@{
                Role   = $Role
                Check  = 'instrumentation output has no "' + $pattern + '"'
                Passed = -not [bool]([regex]::IsMatch($Text, [regex]::Escape($pattern)))
            })
    }
}

function Get-RunVerdict {
    $checks = New-Object System.Collections.ArrayList
    $centralLogcat = Get-Content -LiteralPath $script:CentralLogcatPath -Raw -ErrorAction SilentlyContinue
    $peripheralLogcat = Get-Content -LiteralPath $script:PeripheralLogcatPath -Raw -ErrorAction SilentlyContinue
    if ($null -eq $centralLogcat) { $centralLogcat = '' }
    if ($null -eq $peripheralLogcat) { $peripheralLogcat = '' }

    Test-RequiredMarkers -Text $peripheralLogcat -Patterns $script:PeripheralMarkers -Role 'peripheral' -Checks $checks
    Test-RequiredMarkers -Text $centralLogcat -Patterns $script:CentralMarkers -Role 'central' -Checks $checks

    # Role identity: neither device may claim the other role's PASS line.
    [void]$checks.Add([pscustomobject]@{ Role = 'peripheral'; Check = 'peripheral log has no central PASS'; Passed = -not [bool]([regex]::IsMatch($peripheralLogcat, 'role=central RESULT=PASS')) })
    [void]$checks.Add([pscustomobject]@{ Role = 'central'; Check = 'central log has no peripheral PASS'; Passed = -not [bool]([regex]::IsMatch($centralLogcat, 'role=peripheral RESULT=PASS')) })

    # The SDK recorded in each device's start marker must match the device's real API level.
    [void]$checks.Add([pscustomobject]@{
            Role   = 'central'
            Check  = 'central start marker reports API ' + $script:CentralSdk
            Passed = [bool]([regex]::IsMatch($centralLogcat, 'role=central phase=start sdk=' + $script:CentralSdk + '\b'))
        })
    [void]$checks.Add([pscustomobject]@{
            Role   = 'peripheral'
            Check  = 'peripheral start marker reports API ' + $script:PeripheralSdk
            Passed = [bool]([regex]::IsMatch($peripheralLogcat, 'role=peripheral phase=start sdk=' + $script:PeripheralSdk + '\b'))
        })

    # Neither device may report a skip or a capability limit as a result.
    [void]$checks.Add([pscustomobject]@{ Role = 'peripheral'; Check = 'no INAPPLICABLE on the peripheral (a capability gap, not a transport failure)'; Passed = -not [bool]([regex]::IsMatch($peripheralLogcat, 'INAPPLICABLE')) })
    [void]$checks.Add([pscustomobject]@{ Role = 'central'; Check = 'no INAPPLICABLE on the central (a capability gap, not a transport failure)'; Passed = -not [bool]([regex]::IsMatch($centralLogcat, 'INAPPLICABLE')) })

    $centralOut = Get-Content -LiteralPath $script:CentralStdOutPath -Raw -ErrorAction SilentlyContinue
    $peripheralOut = Get-Content -LiteralPath $script:PeripheralStdOutPath -Raw -ErrorAction SilentlyContinue
    if ($null -eq $centralOut) { $centralOut = '' }
    if ($null -eq $peripheralOut) { $peripheralOut = '' }
    Test-InstrumentationOutput -Text $peripheralOut -Role 'peripheral' -Checks $checks
    Test-InstrumentationOutput -Text $centralOut -Role 'central' -Checks $checks

    return $checks
}

# ---------------------------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------------------------
$failure = $null
$checks = @()
$startedAt = Get-Date

try {
    Write-Step 'DumanMessenger two-device BLE validation (G2-C, unauthenticated transport)'

    if ($AdbPath) {
        $script:AdbExe = $AdbPath
    }
    else {
        $adbCommand = Get-Command adb -ErrorAction SilentlyContinue
        if ($null -ne $adbCommand) { $script:AdbExe = $adbCommand.Source }
    }
    if (-not $script:AdbExe) {
        throw (New-RunFailure 'adb was not found on PATH. Install the Android platform tools, or pass -AdbPath.')
    }
    if (-not (Test-Path -LiteralPath $script:AdbExe)) {
        throw (New-RunFailure ('adb was not found at ' + $script:AdbExe + '.'))
    }
    Write-Ok ('adb: ' + $script:AdbExe)

    $script:AppApkPath = Resolve-Apk -ExplicitPath $AppApk -FileName 'app-debug.apk' -Label 'debug'
    $script:TestApkPath = Resolve-Apk -ExplicitPath $TestApk -FileName 'app-debug-androidTest.apk' -Label 'androidTest/debug'
    Write-Ok ('app APK: ' + $script:AppApkPath)
    Write-Ok ('test APK: ' + $script:TestApkPath)

    if (-not $DryRun) {
        $stamp = $startedAt.ToString('yyyyMMdd-HHmmss')
        $script:RunDir = Join-Path $OutputRoot $stamp
        [void](New-Item -ItemType Directory -Path $script:RunDir -Force)
        $script:LogFile = Join-Path $script:RunDir 'run.log'
        Write-Log ('Run directory: ' + $script:RunDir)
    }

    if ([string]::IsNullOrWhiteSpace($CentralSerial) -or [string]::IsNullOrWhiteSpace($PeripheralSerial)) {
        throw (New-RunFailure 'Both -CentralSerial and -PeripheralSerial are required.')
    }
    if ($CentralSerial -eq $PeripheralSerial) {
        throw (New-RunFailure 'The same serial was given for both roles; a two-device test needs two devices.')
    }

    if ($DryRun) {
        # -DryRun deliberately issues no adb command at all: it only checks the local side
        # (adb present, APKs present, serials distinct) and prints the plan.
        Write-Host ''
        Write-Host '[dry-run] planned steps (nothing is sent to either device):'
        Write-Host ('  1. adb devices                              # both serials listed, state "device"')
        Write-Host ('  2. adb -s SERIAL shell getprop ro.build.version.sdk / ro.product.model  # per device')
        Write-Host ('  3. adb -s SERIAL shell settings get global bluetooth_on                 # per device')
        Write-Host ('  4. adb -s ' + $CentralSerial + ' shell settings get secure location_mode   # only API 23..30, central only')
        Write-Host ('  5. adb -s SERIAL install -r ' + $script:AppApkPath + '                  # app data preserved')
        Write-Host ('  6. adb -s SERIAL install -r -t ' + $script:TestApkPath + '             # instrumentation APK')
        Write-Host ('  7. adb -s SERIAL shell pm grant ' + $script:AppPackage + ' PERMISSION  # declared+required only')
        Write-Host ('  8. adb ' + (ConvertTo-ArgumentString -Arguments (Get-InstrumentAdbArguments -Serial $PeripheralSerial -Role $script:RolePeripheral -Method $script:PeripheralMethod)))
        Write-Host ('  9. wait for "role=peripheral phase=server-start" on ' + $PeripheralSerial + ' (never a fixed sleep)')
        Write-Host (' 10. adb ' + (ConvertTo-ArgumentString -Arguments (Get-InstrumentAdbArguments -Serial $CentralSerial -Role $script:RoleCentral -Method $script:CentralMethod)))
        Write-Host (' 11. wait for both runs, capture each logcat separately, check the exact markers')
        Write-Host ''
        Write-Ok 'Dry run complete; no device was contacted and nothing was installed.'
        return
    }

    Assert-Selection -Serial $CentralSerial -Role 'central'
    Assert-Selection -Serial $PeripheralSerial -Role 'peripheral'
    Write-Ok 'Both expected devices are connected and authorised.'

    $script:CentralSdk = Assert-DeviceProfile -Serial $CentralSerial -Role 'central' -ExpectedModel $CentralModel -ExpectedApi $CentralApiLevel
    $script:PeripheralSdk = Assert-DeviceProfile -Serial $PeripheralSerial -Role 'peripheral' -ExpectedModel $PeripheralModel -ExpectedApi 0

    Assert-BluetoothEnabled -Serial $CentralSerial -Role 'central'
    Assert-BluetoothEnabled -Serial $PeripheralSerial -Role 'peripheral'
    Assert-LocationServices -Serial $CentralSerial -Sdk $script:CentralSdk -Role 'central'

    # Fresh log buffer so markers from an earlier run cannot be mistaken for this one.
    foreach ($pair in @(
            @{ Serial = $CentralSerial; Role = 'central' }
            @{ Serial = $PeripheralSerial; Role = 'peripheral' })) {
        [void](Invoke-Adb -Arguments @('-s', $pair.Serial, 'shell', 'logcat', '-c') -AllowFailure)
        Write-Log ($pair.Role + ': log buffer cleared.')
    }

    if (-not $SkipInstall) {
        Install-Apks -Serial $CentralSerial -Role 'central'
        Install-Apks -Serial $PeripheralSerial -Role 'peripheral'
    }
    else {
        Write-Warn 'Skipping installation (-SkipInstall); assuming both APKs are already installed.'
    }

    Assert-Permissions -Serial $CentralSerial -Role 'central' -Sdk $script:CentralSdk
    Assert-Permissions -Serial $PeripheralSerial -Role 'peripheral' -Sdk $script:PeripheralSdk

    $peripheralRun = Start-Instrumentation -Serial $PeripheralSerial -Role 'peripheral' -Method $script:PeripheralMethod
    Wait-PeripheralReady -Peripheral $peripheralRun

    $centralRun = Start-Instrumentation -Serial $CentralSerial -Role 'central' -Method $script:CentralMethod
    Wait-Instrumentation -Run $centralRun
    Wait-Instrumentation -Run $peripheralRun

    # Persist the complete tagged log for both devices before judging anything.
    $script:CentralLogcatPath = Join-Path $script:RunDir ('central-' + $CentralSerial + '-logcat.txt')
    $script:PeripheralLogcatPath = Join-Path $script:RunDir ('peripheral-' + $PeripheralSerial + '-logcat.txt')
    $script:CentralStdOutPath = $centralRun.StdOutPath
    $script:PeripheralStdOutPath = $peripheralRun.StdOutPath
    Set-Content -LiteralPath $script:CentralLogcatPath -Value (Get-LogcatMarkers -Serial $CentralSerial) -Encoding UTF8
    Set-Content -LiteralPath $script:PeripheralLogcatPath -Value (Get-LogcatMarkers -Serial $PeripheralSerial) -Encoding UTF8

    $checks = Get-RunVerdict
}
catch {
    $failure = $_.Exception.Message
}
finally {
    foreach ($process in $script:InstrumentationProcesses) { Stop-InstrumentationProcess -Process $process }

    # Only a run that already failed or timed out is force-stopped: a test that is still running
    # legitimately is never killed.
    if ($failure -and -not $DryRun) {
        foreach ($serial in @($CentralSerial, $PeripheralSerial)) {
            try { [void](Invoke-Adb -Arguments @('-s', $serial, 'shell', 'am', 'force-stop', $script:AppPackage) -AllowFailure) }
            catch { Write-Warn ('Could not force-stop ' + $script:AppPackage + ' on ' + $serial + '.') }
        }
    }

    if ($script:GrantedPermissions.Count -gt 0) {
        Write-Log ('Runtime permissions granted by this runner: ' + (($script:GrantedPermissions |
            ForEach-Object { $_.Serial + ':' + $_.Permission }) -join ', ') + ' (left granted: the app ' +
            'needs them for its own BLE screens, and revoking could undo your own decision).')
    }
}

# ---------------------------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------------------------
$failed = @()
if ($failure) { $failed += $failure }
if (@($checks).Count -gt 0) { $failed += @($checks | Where-Object { -not $_.Passed } | ForEach-Object { $_.Role + ': ' + $_.Check }) }

$lines = @()
$lines += 'DumanMessenger two-device BLE validation'
$lines += 'Started: ' + $startedAt.ToString('yyyy-MM-dd HH:mm:ss')
$lines += 'Central:    ' + $CentralSerial
$lines += 'Peripheral: ' + $PeripheralSerial
$lines += ''
if (@($checks).Count -gt 0) {
    $lines += 'Checks:'
    foreach ($check in $checks) {
        $mark = if ($check.Passed) { 'PASS' } else { 'FAIL' }
        $lines += ('  [' + $mark + '] ' + $check.Role.PadRight(10) + ' ' + $check.Check)
    }
    $lines += ''
}
if ($failed.Count -eq 0) {
    $lines += 'RESULT: PASS - both devices reported the exact expected markers and a two-way exchange.'
    $lines += 'Scope: transport only. This is not authentication, encryption or delivery evidence.'
}
else {
    $lines += 'RESULT: FAIL'
    foreach ($item in $failed) { $lines += '  - ' + $item }
}

foreach ($line in $lines) { Write-Host $line }
if ($script:RunDir) {
    $summaryPath = Join-Path $script:RunDir 'summary.txt'
    Set-Content -LiteralPath $summaryPath -Value ($lines -join [Environment]::NewLine) -Encoding UTF8
    Write-Host ''
    Write-Host ('Logs: ' + $script:RunDir)
}

if ($failed.Count -eq 0) { exit 0 }
exit 1
