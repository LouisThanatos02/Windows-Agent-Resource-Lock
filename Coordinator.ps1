# Cooperative, process-independent resource claims. All slots use one local registry.
function Resolve-ParallelResource {
    param([string]$Key)
    $name=$Key.Trim().ToLowerInvariant()
    if ($name -in @('desktop','browser','clipboard','mouse','keyboard','ego')){return 'desktop'}
    if ($name -match '^gpu(:([1-9][0-9]?|0))?$'){return $name}
    if ($name -match '^port:([1-9][0-9]{0,4})$' -and [int]$Matches[1] -le 65535){return $name}
    if ($name -match '^service:[a-z0-9][a-z0-9._-]{0,63}$'){return $name}
    throw "Invalid shared resource: $Key"
}

function Resolve-ParallelPath {
    param([string]$Value)
    $name=$Value.Replace('/','\')
    if ($name -notmatch '^[a-z]:\\' -or $name.Substring(2) -match '[<>:"|?*\x00-\x1f]'){throw "Use absolute local paths only: $name"}
    foreach($part in $name.Substring(3).Split('\')){
        if ($part -notin @('.','..') -and $part -match '[ .]$|~\d+(\.|$)'){throw "Ambiguous path: $name"}
    }
    $full=[IO.Path]::GetFullPath($name)
    if (![IO.Directory]::Exists([IO.Path]::GetPathRoot($full))){throw "Drive unavailable: $name"}
    $probe=$full
    while($probe){
        if (Test-Path -LiteralPath $probe -ErrorAction Stop){
            if([IO.File]::GetAttributes($probe) -band [IO.FileAttributes]::ReparsePoint){throw "Use the real path, not a link: $probe"}
        }
        $probe=[IO.Path]::GetDirectoryName($probe)
    }
    return 'path:'+$full.TrimEnd('\').ToLowerInvariant()
}

function Test-ParallelOverlap {
    param([string]$Left,[string]$Right)
    if ($Left -eq $Right){return $true}
    if ($Left -eq 'gpu' -and $Right.StartsWith('gpu:')){return $true}
    if ($Right -eq 'gpu' -and $Left.StartsWith('gpu:')){return $true}
    if ($Left.StartsWith('path:') -and $Right.StartsWith('path:')){
        return ($Left.StartsWith($Right+'\',[StringComparison]::OrdinalIgnoreCase) -or $Right.StartsWith($Left+'\',[StringComparison]::OrdinalIgnoreCase))
    }
    return $false
}

function Invoke-ParallelLock {
    [CmdletBinding()]
    param(
        [ValidateSet('A','B','C')][string]$Slot,
        [string]$Job,
        [Parameter(Mandatory)][ValidateSet('take','release','list','recover')][string]$Operation,
        [string[]]$Use=@(), [string[]]$Path=@(), [string]$Ticket,
        [string]$Directory=(Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'AgentResourceLock\coordination')
    )
    $ErrorActionPreference='Stop'
    if($Operation -in @('take','release') -and (!$Slot -or $Job -notmatch '^[a-z0-9_-]{1,96}$')){throw 'A slot and distinct chat ID are required.'}
    if($Operation -eq 'take'){
        $keys=@(foreach($u in $Use){Resolve-ParallelResource $u})
        $keys+=@(foreach($p in $Path){Resolve-ParallelPath $p})
        if(!$keys.Count){throw 'Supply -Use and/or -Path.'}
    }
    [void][IO.Directory]::CreateDirectory($Directory)
    if ([IO.File]::GetAttributes($Directory) -band [IO.FileAttributes]::ReparsePoint){throw 'Lock registry cannot be a link.'}
    $file=Join-Path $Directory 'claims.json'
    $guard=Join-Path $Directory 'claims.guard'
    $pending=Join-Path $Directory ('claim.'+[guid]::NewGuid().ToString('N')+'.tmp')
    $deadline=[datetime]::UtcNow.AddSeconds(6)
    $handle=$null
    try{
        while(!$handle){
            try {$handle=[IO.File]::Open($guard,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)}
            catch [IO.IOException]{
                if ([datetime]::UtcNow -ge $deadline){throw 'Lock registry is busy or unavailable. Do not start work.'}
                Start-Sleep -Milliseconds 40
            }
        }
        $items=@()
        if([IO.File]::Exists($file)){
            if ([IO.File]::GetAttributes($file) -band [IO.FileAttributes]::ReparsePoint){throw 'Refusing redirected registry.'}
            $state=ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($file)) -ErrorAction Stop
            if($state.version -ne 1 -or $state.items -isnot [array]){throw 'Invalid registry. Do not start work.'}
            $items=@($state.items)
            foreach($row in $items){
                if($row.slot -notin @('A','B','C') -or !$row.job -or $row.ticket -notmatch '^[a-f0-9]{16}$' -or $row.keys -isnot [array] -or !$row.keys.Count){throw 'Invalid claim. Do not start work.'}
            }
        }
        if($Operation -eq 'list'){return [pscustomobject]@{state='listed';items=$items}}
        if($Operation -in @('release','recover')){
            $match=@($items | Where-Object { $_.ticket -eq $Ticket })
            if($match.Count -ne 1 -or ($Operation -eq 'release' -and ($match[0].slot -ne $Slot -or $match[0].job -ne $Job))){
                return [pscustomobject]@{state='denied'}
            }
            $items=@($items | Where-Object { $_.ticket -ne $Ticket })
            $result=[pscustomobject]@{state='released';ticket=$Ticket}
        }else{
            $mine=$null
            foreach($row in $items){
                if($row.slot -eq $Slot -and $row.job -eq $Job){$mine=$row;continue}
                foreach($k in $keys){
                    foreach($other in $row.keys){
                        if(Test-ParallelOverlap $k $other){
                            return [pscustomobject]@{state='busy';slot=$row.slot;resource=$other;since=$row.since}
                        }
                    }
                }
            }
            if(!$mine){
                $mine=[pscustomobject]@{slot=$Slot;job=$Job;ticket=[guid]::NewGuid().ToString('N').Substring(0,16);since=[datetime]::Now.ToString('yyyy-MM-dd HH:mm:ss');keys=@()}
                $items+=@($mine)
            }
            $mine.keys=@(($mine.keys+$keys) | Sort-Object -Unique)
            $result=[pscustomobject]@{state='granted';slot=$Slot;ticket=$mine.ticket;keys=$mine.keys}
        }
        $text=ConvertTo-Json -InputObject ([ordered]@{version=1;items=$items}) -Depth 6 -Compress
        [IO.File]::WriteAllText($pending,$text)
        if([IO.File]::Exists($file)){
            [IO.File]::Replace($pending,$file,(Join-Path $Directory 'previous.json'))
        }else{[IO.File]::Move($pending,$file)}
        return $result
    }finally{
        if($handle){$handle.Dispose()}
    }
}
