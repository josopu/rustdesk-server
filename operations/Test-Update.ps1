# Test the production activation transaction against disposable files only.
# Requires Windows PowerShell; no real service or network commands are invoked.
$ErrorActionPreference='Stop'
$testRoot=Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
$ops=Join-Path $testRoot 'maintenance'
$stage=Join-Path $ops 'stage'
New-Item $stage -ItemType Directory -Force | Out-Null
$settings=@{databaseDirectory=$testRoot;privateAddress='192.0.2.1';repository='test';commit='test'}
$settings|ConvertTo-Json|Set-Content "$ops\settings.json"
$original=Get-Content (Join-Path $PSScriptRoot 'Update.ps1') -Raw
$replace=@'
function Get-Release {
 $hashes=@{}
 foreach($file in $files){$hashes[$file]=(Get-FileHash "$cache\$file").Hash}
 $script:candidate=@{release='1.0.1';tag='test-tag';hashes=$hashes}
}
function Require-Idle {if($env:TEST_CASE -eq 'busy'){throw 'DEFER: busy'}}
function Get-NetIPAddress {return $true}
function Get-NetTCPConnection {return $true}
function Get-NetFirewallRule {1..6 | ForEach-Object {[pscustomobject]@{Enabled='True';Action='Block'}}}
function Get-Process {return $null}
function Stop-Servers {Set-Content "$base\stopped" 'yes'}
function Start-Servers {Set-Content "$base\stopped" 'no'}
function Test-Deployment {
 Set-Content $db 'new data'
 if($env:TEST_CASE -eq 'failure'){throw 'deliberate test failure'}
}
function Write-EventLog {}
function Start-Sleep {}
'@
$pos=$original.IndexOf('$lock=[IO.File]::Open')
if($pos -lt 0){throw 'Update transaction not found'}
$test=$original.Substring(0,$pos)+$replace+[Environment]::NewLine+$original.Substring($pos)
$test=$test.Replace('Stop-Service $name -ErrorAction Stop','throw "Unexpected real service call"').Replace('Start-Service $name','throw "Unexpected real service call"')
Set-Content "$ops\test.ps1" $test
foreach($file in 'hbbs.exe','hbbr.exe'){
 Set-Content "$testRoot\$file" 'old'
 Set-Content "$stage\$file" 'new'
}
Set-Content "$testRoot\db_v2.sqlite3" 'original'
function Check-Result($expected,$database){
 foreach($file in 'hbbs.exe','hbbr.exe'){
  if((Get-Content "$testRoot\$file") -ne $expected){throw "Wrong $file"}
 }
 if((Get-Content "$testRoot\db_v2.sqlite3") -ne $database){throw 'Wrong DB'}
 if(Test-Path "$ops\pending.json"){throw 'Unfinished transaction'}
}
$env:TEST_CASE='busy'
& powershell.exe -NoProfile -NonInteractive -File "$ops\test.ps1"
if($LASTEXITCODE -or (Test-Path "$testRoot\stopped")){throw 'Busy state failure'}
Check-Result old original
$env:TEST_CASE='failure'
& powershell.exe -NoProfile -NonInteractive -File "$ops\test.ps1"
if(!$LASTEXITCODE -or !(Test-Path "$ops\paused")){throw 'Rollback missing'}
Check-Result old original
Remove-Item -LiteralPath "$ops\paused"
Start-Sleep 1
$env:TEST_CASE='success'
& powershell.exe -NoProfile -NonInteractive -File "$ops\test.ps1"
if($LASTEXITCODE){throw 'Activation failed'}
Check-Result new 'new data'
& powershell.exe -NoProfile -NonInteractive -File "$ops\test.ps1" -Rollback
if($LASTEXITCODE){throw 'Manual rollback failed'}
Check-Result old original
Write-Output 'PASS: busy, failed activation, successful activation, manual rollback'
