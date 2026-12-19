$ErrorActionPreference='Stop'
$lib=Join-Path $PSScriptRoot 'Coordinator.ps1'
if(!(Test-Path $lib)){throw 'No shared lock coordinator installed'}
. $lib
$root=Join-Path ([IO.Path]::GetTempPath()) ('locks-' + [guid]::NewGuid().ToString('N'))
$folder=Join-Path $root '客戶 資料'
[void][IO.Directory]::CreateDirectory($folder)
$count=0
function Assert-Check($ok,$message){ if(!$ok){throw $message}; $script:count++ }
function Invoke-TestLock($slot,$thread,$op,$resource=@(),$pathlist=@(),$id=''){
    Invoke-ParallelLock -Directory $root -Slot $slot -Job $thread -Operation $op -Use $resource -Path $pathlist -Ticket $id
}
$r=Invoke-TestLock 'A' 'one' take @('desktop','gpu:0','port:8188') @("$folder\Team\")
Assert-Check ($r.state -eq 'granted') 'first grant'
$ticket=$r.ticket
Assert-Check ((Invoke-TestLock 'A' 'one' take 'desktop').ticket -eq $ticket) 'same owner should reenter'
Assert-Check ((Invoke-TestLock 'A' 'other' take 'desktop').state -eq 'busy') 'same slot other chat collision'
Assert-Check ((Invoke-TestLock 'B' 'one' take 'browser').state -eq 'busy') 'browser must conflict with desktop'
Assert-Check ((Invoke-TestLock 'B' 'two' take 'gpu').state -eq 'busy') 'gpu all collision'
Assert-Check ((Invoke-TestLock 'C' 'three' take 'gpu:1').state -eq 'granted') 'independent gpu blocked'
Assert-Check ((Invoke-TestLock 'B' 'two' take @('port:3000','port:8188')).state -eq 'busy') 'atomic group contention'
Assert-Check ((Invoke-TestLock 'C' 'three' take 'port:3000').state -eq 'granted') 'partial lock leaked'
Assert-Check ((Invoke-TestLock 'B' 'two' take @() "$folder\TEAM\..\team\a.txt").state -eq 'busy') 'case and child path'
Assert-Check ((Invoke-TestLock 'B' 'two' take @() $folder).state -eq 'busy') 'parent path collision'
Assert-Check ((Invoke-TestLock 'B' 'two' take @() "$folder\Team-other").state -eq 'granted') 'separate path blocked'
Assert-Check ((Invoke-TestLock 'B' 'two' release @() @() $ticket).state -eq 'denied') 'released another owner'
Assert-Check ((Invoke-TestLock 'A' 'one' release @() @() 'stale').state -eq 'denied') 'stale token revoked a new job'
Assert-Check ((Invoke-TestLock 'A' 'one' release @() @() $ticket).state -eq 'released') 'release failed'
Assert-Check ((Invoke-TestLock 'B' 'two' take 'desktop').state -eq 'granted') 'resource not returned'
Assert-Check (@((Invoke-TestLock 'B' 'two' list).items).Count -eq 2) 'expected two owners'
foreach($bad in @('','gpu:-1','port:0','port:99999','port:abc','desk','gpu:01','port:080')){
    $caught=$false
    try {$null=Invoke-TestLock 'A' 'one' take $bad}catch{$caught=$true}
    Assert-Check $caught "accepted bad input $bad"
}
foreach($bad in @('relative\folder','C:\temp.\file','\\server\share\work','C:\dir\file:stream')){
    $caught=$false
    try {$null=Invoke-TestLock 'A' 'one' take @() $bad}catch{$caught=$true}
    Assert-Check $caught "bad path $bad"
}
$raceDir=Join-Path $root 'race'
$jobs=@()
foreach ($n in 1..10){
   $jobs+=Start-ThreadJob -ThrottleLimit 10 -ScriptBlock {
        param($source,$dir,$i)
        . $source
        Invoke-ParallelLock -Directory $dir -Slot 'C' -Job "r$i" -Operation take -Use desktop
    } -ArgumentList $lib,$raceDir,$n
}
$all=@($jobs|Wait-Job -Timeout 20|Receive-Job)
$jobs | Remove-Job -Force
Assert-Check (@($all|Where-Object state -eq 'granted').Count -eq 1 -and @($all|Where-Object state -eq 'busy').Count -eq 9) '10 writers must produce 1 winner'
[IO.File]::WriteAllText((Join-Path $root 'claims.json'),'{bad')
$caught=$false
try { $null=Invoke-TestLock 'A' 'one' take 'gpu:0' }catch{ $caught=$true }
Assert-Check $caught 'corrupt state must fail closed'
"PASS $count lock assertions, race 1/10 winner"
