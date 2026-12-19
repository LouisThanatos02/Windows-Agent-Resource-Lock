# Windows Agent Resource Lock

A small PowerShell helper for coordinating three local workers on Windows. It detects overlapping folders and handles claims for the desktop, GPUs, ports and named services. Each worker can request several resources in one operation. A busy result leaves the existing claims untouched.

## Quick start

Use PowerShell 7 on Windows with a writable local profile. Each independent job needs a distinct identifier. The example reserves GPU 0 and a folder together. Change those values to match your actual work.

~~~powershell
. .\Coordinator.ps1
$job = [guid]::NewGuid().ToString('N')
$path = Join-Path $env:TEMP 'example-project'
$claim = Invoke-ParallelLock -Operation take -Slot A -Job $job -Use 'gpu:0' -Path $path
if ($claim.state -eq 'granted') {
    try {
        # Run the work that needs the GPU and folder here.
        'Acquired'
    } finally {
        Invoke-ParallelLock -Operation release -Slot A -Job $job -Ticket $claim.ticket
    }
} else {
    'Busy. Retry later.'
}
~~~

## Scope and limits

- Workers A, B and C must use the same Windows user and registry directory. Each additional successful request by the same slot and job extends one ticket. Releasing the ticket releases all its claims.
- The default directory is %LOCALAPPDATA%\AgentResourceLock\coordination. Use the same -Directory everywhere to change it. Keep it on a trusted local disk.
- Use real, absolute local paths. Avoid links, network drives, short names and aliased paths. The registry does not block writes by applications that ignore it.
- Claims survive process exits. Before manual recovery, check the original worker and the actual resource. The list and recover operations are for trusted local operators. Keep registry files and tickets private.
- A desktop claim also covers keyboard, mouse, browser and clipboard requests. A GPU claim does not verify that hardware is available.

Run the tests in a separate PowerShell process.

~~~powershell
pwsh -NoProfile -File .\Coordinator.Tests.ps1
~~~

## 繁體中文

這個工具讓三個本機工作者協調檔案、桌面、GPU、連接埠和共用服務。只有取得 granted 才能操作。busy 時請先做其他工作，結束後用自己的票釋放。申領範圍只對採用同一套規則的程式有效。請勿將共用記錄、工作內容或登入資料提交到公開庫。
