param([switch]$HostDetails)
$ErrorActionPreference = 'Stop'
$os = Get-CimInstance Win32_OperatingSystem -OperationTimeoutSec 5
$sample = [ordered]@{
    timestamp = [DateTime]::UtcNow.ToString('o')
    freePhysicalMemoryBytes = [long]$os.FreePhysicalMemory * 1024
}
if ($HostDetails) {
    $machine = Get-CimInstance Win32_ComputerSystem -OperationTimeoutSec 5
    $sample.host = @{
        os = $os.Caption
        version = $os.Version
        build = $os.BuildNumber
        cpu = @(Get-CimInstance Win32_Processor -OperationTimeoutSec 5 | Select-Object Name, NumberOfCores, NumberOfLogicalProcessors)
        logicalProcessors = $machine.NumberOfLogicalProcessors
        physicalMemoryBytes = [long]$machine.TotalPhysicalMemory
        nativeTar = Join-Path $env:SystemRoot 'System32/tar.exe'
        tarVersion = (& (Join-Path $env:SystemRoot 'System32/tar.exe') --version | Out-String).Trim()
    }
}
# No arguments, environment, usernames, or recursive file traversal. CPU time
# and I/O counters are cumulative, so successive samples show forward progress.
$names = @('tar.exe','bsdtar.exe','rustc.exe','hutch.exe','hutch-canary.exe','bun.exe','MsMpEng.exe','node.exe','pwsh.exe')
$predicate = ($names | ForEach-Object { "Name='$_'" }) -join ' OR '
$properties = 'Name,ProcessId,ParentProcessId,SessionId,CreationDate,Priority,KernelModeTime,UserModeTime,WorkingSetSize,PrivatePageCount,ThreadCount,ReadTransferCount,WriteTransferCount'
$sample.processes = @(Get-CimInstance -Query "SELECT $properties FROM Win32_Process WHERE $predicate" -OperationTimeoutSec 5 | ForEach-Object {
    $priorityClass = $null
    try { $priorityClass = (Get-Process -Id $_.ProcessId -ErrorAction Stop).PriorityClass.ToString() } catch {}
    [ordered]@{
        name = $_.Name
        pid = $_.ProcessId
        parentPid = $_.ParentProcessId
        sessionId = $_.SessionId
        createdAt = $_.CreationDate
        basePriority = $_.Priority
        priorityClass = $priorityClass
        cpuSeconds = ([double]$_.KernelModeTime + [double]$_.UserModeTime) / 10000000
        workingSetBytes = [long]$_.WorkingSetSize
        privateBytes = [long]$_.PrivatePageCount
        threadCount = $_.ThreadCount
        readBytes = [long]$_.ReadTransferCount
        writeBytes = [long]$_.WriteTransferCount
    }
})
$sample | ConvertTo-Json -Depth 8 -Compress
