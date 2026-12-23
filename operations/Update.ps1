# Windows service activation for a locally approved compatibility build.
#Requires -RunAsAdministrator
param([switch]$Rollback, [switch]$CheckOnly)
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
$base=Split-Path $PSScriptRoot -Parent
Set-Location -LiteralPath $PSScriptRoot
$settings=Get-Content .\settings.json -Raw | ConvertFrom-Json
$env:RELAY_TEST_LOCAL_IP=$settings.privateAddress
$state=Join-Path $PSScriptRoot 'current.json'
$pending=Join-Path $PSScriptRoot 'pending.json'
$flag=Join-Path $PSScriptRoot 'paused'
$cache=Join-Path $PSScriptRoot 'stage'
$db=Join-Path $settings.databaseDirectory 'db_v2.sqlite3'
$services=@('AyawuskiID','AyawuskiRelay')
$files=@('hbbs.exe','hbbr.exe')
function Report([string]$message){
 $line="$(Get-Date -Format s) $message"
 Add-Content -LiteralPath "$PSScriptRoot\status.log" -Value $line
 Write-Output $line
}
function Require-Idle {
 $sessions=Get-NetTCPConnection -ErrorAction Stop | Where-Object State -eq Established | Where-Object {
  $_.LocalPort -in 21118,21216,21217,21218,21219 -or $_.OwningProcess -in $clientPids
 }
 if($sessions){throw 'DEFER: active RustDesk work'}
}
function Test-Deployment {
 $running=Get-Service -Name $services | Where-Object Status -eq Running
 if(@($running).Count -ne 2){throw 'Server stopped'}
 & $settings.python -I -B "$PSScriptRoot\probe.py" "$base\data" --port 21216 --running
 if($LASTEXITCODE){throw 'Signed-in lookup or relay check failed'}
 if(!(Get-NetTCPConnection -LocalPort 21118 -State Listen -ErrorAction Stop)){throw 'Direct listener unavailable'}
 if(!(Get-NetUDPEndpoint -LocalPort 21216 -ErrorAction Stop)){throw 'Registration listener unavailable'}
}
function Stop-Servers {
 foreach($name in $services){Stop-Service $name -ErrorAction Stop}
}
function Start-Servers {
 foreach($name in $services){Start-Service $name}
 Start-Sleep 4
}
function Restore-Previous($entry){
 $folder=$entry.backup
 if(!$folder -or !(Test-Path "$folder\hbbs.exe") -or !(Test-Path "$folder\hbbr.exe")){throw 'No rollback available'}
 Set-Content $flag 'Updates paused after rollback'
 Stop-Servers
 foreach($file in $files){Copy-Item "$folder\$file" "$base\$file" -Force}
 foreach($suffix in '','-wal','-shm'){
  if(Test-Path "$db$suffix"){Copy-Item "$db$suffix" "$folder\after-failure$suffix" -Force}
  if(Test-Path "$folder\db$suffix"){Copy-Item "$folder\db$suffix" "$db$suffix" -Force}
  elseif($suffix -and (Test-Path "$db$suffix")){Remove-Item -LiteralPath "$db$suffix"}
 }
 if(Test-Path "$folder\current.json"){Copy-Item "$folder\current.json" $state -Force}
 elseif(Test-Path $state){Remove-Item -LiteralPath $state}
 Start-Servers
 if(Test-Path $pending){Remove-Item -LiteralPath $pending}
 Report "Rolled back to $folder. Automatic updates paused."
}
function Get-Api([string]$endpoint){
 Invoke-RestMethod -Uri "https://api.github.com/repos/$endpoint" -TimeoutSec 30 -Headers @{'User-Agent'='RustDesk-Private-Update'}
}
function Get-Release {
 $project=$settings.repository
 $approved=$settings.commit
 $updater=Get-Api "$project/actions/workflows/compat.yml"
 if($updater.state -ne 'active'){throw 'GitHub build schedule disabled'}
 $stable=(Get-Api 'rustdesk/rustdesk-server/releases/latest').tag_name
 if($stable -notmatch '^\d+\.\d+\.\d+$'){throw 'Invalid release identifier'}
 $tag="compat-$stable-$approved"
 if(Test-Path $state){
  $old=Get-Content $state -Raw | ConvertFrom-Json
  if([version]$stable -lt [version]$old.release){throw 'Refusing downgrade'}
  if($tag -eq $old.tag -or ($stable -eq $old.release -and $old.tag -eq $settings.acceptedTag)){
   foreach($file in $files){
    if((Get-FileHash "$base\$file").Hash -ne $old.hashes.$file){throw 'Installed binary changed'}
   }
   if(@(Get-Service $services | Where-Object Status -eq Running).Count -ne 2){throw 'Services offline'}
   Report "Current $stable"
   return
  }
 }
 $latest=Get-Api "$project/releases/tags/$tag"
 if($latest.author.login -ne 'github-actions[bot]' -or $latest.draft -or $latest.prerelease -or $latest.tag_name -cne $tag -or $latest.target_commitish -ne $approved){throw 'Untrusted release'}
 $runs=Get-Api "$project/actions/workflows/compat.yml/runs?head_sha=$approved&branch=master&per_page=20"
 $verified=$false
 foreach($run in $runs.workflow_runs){
  if($run.head_sha -ne $approved -or $run.event -notin 'push','schedule','workflow_dispatch' -or [datetime]$run.created_at -gt [datetime]$latest.published_at -or [datetime]$run.updated_at -lt [datetime]$latest.created_at){continue}
  $jobs=(Get-Api "$project/actions/runs/$($run.id)/jobs").jobs
  $passed=@($jobs | Where-Object conclusion -eq 'success' | ForEach-Object {$_.name})
  if('build' -in $passed -and 'publish' -in $passed){$verified=$true;break}
 }
 if(!$verified){throw 'No matching successful Windows build and release'}
 $upstream=(Get-Api "rustdesk/rustdesk-server/commits/$stable").sha
 foreach($file in @('build.json')+$files){
  $asset=@($latest.assets|Where-Object name -eq $file)
  $uri="https://github.com/$project/releases/download/$tag/$file"
  if($asset.Count -ne 1 -or $asset[0].browser_download_url -cne $uri -or $asset[0].digest -notmatch '^sha256:[0-9a-f]{64}$' -or $asset[0].size -gt 100MB){throw 'Unexpected asset'}
  Invoke-WebRequest $uri -UseBasicParsing -OutFile "$cache\$file" -TimeoutSec 120
  if(('sha256:'+(Get-FileHash "$cache\$file").Hash) -ne $asset[0].digest){throw 'Invalid asset digest'}
 }
 $build=Get-Content "$cache\build.json" -Raw | ConvertFrom-Json
 if($build.release -ne $stable -or $build.commit -ne $approved -or $build.upstream -ne $upstream){throw 'Unexpected source revision'}
 $hashes=@{}
 foreach($file in $files){$hashes[$file]=(Get-FileHash "$cache\$file").Hash}
 $script:candidate=@{release=$stable;tag=$tag;hashes=$hashes}
 Report "Verified $tag"
}
$lock=[IO.File]::Open("$PSScriptRoot\run.lock",'OpenOrCreate','ReadWrite','None')
try{
 $clientPids=@((Get-Process RustDesk -ErrorAction SilentlyContinue).Id)
 if(Test-Path $pending){
  $entry=Get-Content $pending -Raw|ConvertFrom-Json
  if($entry.phase -eq 'stopping'){Start-Servers; Remove-Item -LiteralPath $pending; Report 'Recovered interrupted stop'; return}
  Restore-Previous $entry
  return
 }
 if($Rollback){Require-Idle;Restore-Previous (Get-Content $state -Raw|ConvertFrom-Json);return}
 if(Test-Path $flag){Report 'Paused';return}
 $candidate=$null
 Get-Release
 if(!$candidate -or $CheckOnly){return}
 if(!(Get-NetIPAddress -IPAddress $settings.privateAddress -ErrorAction SilentlyContinue)){throw 'DEFER: private network down'}
 if(!(Get-NetTCPConnection -LocalPort 21118 -State Listen -ErrorAction Stop)){throw 'Direct fallback absent'}
 if(!(Test-Path $db)){throw 'Registry absent'}
 if(@(Get-NetFirewallRule -Group 'Ayawuski RustDesk OSS' -PolicyStore ActiveStore | Where-Object {$_.Enabled -eq 'True' -and $_.Action -eq 'Block'}).Count -lt 6){throw 'Check firewall'}
 $folder=Join-Path $PSScriptRoot ('backup-'+(Get-Date -Format yyyyMMddHHmmss))
 Require-Idle
 New-Item $folder -ItemType Directory | Out-Null
 foreach($file in $files){Copy-Item "$base\$file" "$folder\$file"}
 if(Test-Path $state){Copy-Item $state "$folder\current.json"}
 $candidate.backup=$folder
 $candidate.phase='stopping'
 $candidate | ConvertTo-Json | Set-Content $pending
 try{
  Stop-Servers
  foreach($suffix in '','-wal','-shm'){if(Test-Path "$db$suffix"){Copy-Item "$db$suffix" "$folder\db$suffix"}}
  if(!(Test-Path "$folder\db")){throw 'Missing registry backup'}
  $candidate.phase='installing'
  $candidate | ConvertTo-Json | Set-Content "$pending.tmp"
  Move-Item "$pending.tmp" $pending -Force
  foreach($file in $files){
   Copy-Item "$cache\$file" "$base\$file" -Force
   if((Get-FileHash "$base\$file").Hash -ne $candidate.hashes.$file){throw 'Installed digest mismatch'}
  }
  Start-Servers
  Test-Deployment
  Start-Sleep 5
  Test-Deployment
  $candidate | ConvertTo-Json | Set-Content $state
  Remove-Item -LiteralPath $pending
  Report "Activated $($candidate.tag)"
 }catch{
  $err=$_
  if((Get-Content $pending -Raw|ConvertFrom-Json).phase -eq 'installing'){Restore-Previous $candidate}
  else{Start-Servers;Remove-Item -LiteralPath $pending}
  throw $err
 }
}catch{
 Report $_.Exception.Message
 if($_.Exception.Message -notlike 'DEFER:*'){Write-EventLog -LogName Application -Source 'RustDeskPrivateUpdater' -EntryType Error -EventId 101 -Message $_.Exception.Message -ErrorAction SilentlyContinue;exit 1}
}finally{$lock.Dispose()}
