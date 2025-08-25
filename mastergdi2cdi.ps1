<# =========================================================================================
 m@_scripts - mastergdi2cdi.ps1
 All-in-one Dreamcast GDI -> CDI converter with size-cap and optional trimming.

 EXTERNAL TOOLS (put in Tools dir unless installed system-wide)
   REQUIRED:
     - sys\cdi4dc.exe       (builds CDI from ISO)
     - sys\mkisofs.exe      (builds ISO from extracted files)
   OPTIONAL (multiple extract strategies; we try several in order):
     - OSFMount (C:\Program Files\OSFMount\OSFMount.exe)
     - ImDisk   (Tools\imdisk\imdisk*.exe or system-installed imdisk.exe)
     - bsdtar   (Tools\bsdtar\bsdtar.exe or system tar.exe)
     - 7-Zip    (Tools\sys\7z.exe)  ← now a late fallback
     - gditools.py + Python (Tools\gditools.py)  ← final fallback
     - sys\bin2iso.exe (optional, rarely needed with mounting strategy)
     - sys\ffmpeg.exe (only if TrimProfile Aggressive and you want audio downsample)

 USAGE (PowerShell 7+):
   pwsh -NoLogo -File "$env:USERPROFILE\Downloads\mastergdi2cdi.ps1" `
     -GameRoot "E:\Games" `
     -OutRoot  "C:\CDI_Output" `
     -Tools    "C:\dc_tools" `
     -IPBin    "C:\dc_tools\IP.BIN" `
     -Layout   AudioData `
     -UseGdiTools `
     -AdminMount `
     -TrimProfile Light `
     -MaxMB 700 `
     -DoIt
========================================================================================= #>

[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$GameRoot,
  [string]$OutRoot = "C:\CDI_Output",
  [string]$Tools   = "C:\dc_tools",
  [string]$IPBin   = "",

  [ValidateSet("AudioData","DataData")]
  [string]$Layout = "AudioData",

  [switch]$UseGdiTools,
  [string]$GdiToolsPy = "",

  # Prefer to mount with OSFMount / ImDisk (requires elevation)
  [switch]$AdminMount,

  [int]$MaxMB = 700,

  [ValidateSet("None","Light","Aggressive")]
  [string]$TrimProfile = "None",
  [string]$TrimRulesCsv = "",
  [string]$FFmpegPath = "",

  # Optional explicit tool paths (override auto-detect)
  [string]$OSFMountExe = "",
  [string]$ImDiskExe   = "",
  [string]$BsdtarExe   = "",
  [string]$IsoBusterExe = "",   # for manual/advanced use (not used unless wired later)

  [switch]$DoIt,
  [string]$OverridesCsv = "",
  [string]$SummaryCsv   = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# ----------------------- Logging helpers -----------------------
function Get-TimeStamp { Get-Date -Format "yyyy-MM-dd HH:mm:ss" }
function LogInfo($msg){ Write-Host    ("[{0}] {1}" -f (Get-TimeStamp), $msg) }
function LogWarn($msg){ Write-Warning ("[{0}] {1}" -f (Get-TimeStamp), $msg) }
function LogErr ($msg){ Write-Error   ("[{0}] {1}" -f (Get-TimeStamp), $msg) }

# ----------------------- Utilities -----------------------------
function Require-Path {
  param([string]$Path,[string]$Hint)
  if(-not (Test-Path -LiteralPath $Path)){ throw "Missing: $Path ($Hint)" }
}
function Detect-CheatsFolder {
  param([string]$ToolsRoot)
  $c1=Join-Path $ToolsRoot "cheats"
  $c2=Join-Path $ToolsRoot "cheets"
  if(Test-Path $c1){return $c1}
  elseif(Test-Path $c2){return $c2}
  else{return $null}
}
function Find-7z {
  param([string]$Tools)
  $candidates = @(
    (Join-Path $Tools "sys\7z.exe"),
    (Join-Path $Tools "7z.exe"),
    "C:\Program Files\7-Zip\7z.exe",
    "C:\Program Files (x86)\7-Zip\7z.exe"
  )
  foreach($p in $candidates){ if(Test-Path $p){ return $p } }
  try { (Get-Command 7z -ErrorAction Stop).Source } catch { $null }
}
function Find-Optional {
  param([string]$Tools,[string]$Relative)
  $p=Join-Path $Tools $Relative
  if(Test-Path $p){$p}else{$null}
}
function Resolve-ToolPath {
  param(
    [string]$ExplicitPath,
    [string[]]$CommonPaths,
    [string]$CmdName
  )
  if(-not [string]::IsNullOrWhiteSpace($ExplicitPath) -and (Test-Path $ExplicitPath)){
    return $ExplicitPath
  }
  foreach($p in $CommonPaths){ if(Test-Path $p){ return $p } }
  if(-not [string]::IsNullOrWhiteSpace($CmdName)){
    try { return (Get-Command $CmdName -ErrorAction Stop).Source } catch { }
  }
  return $null
}
function Normalize-Title($name){
  $n=$name.Trim()
  $n=$n -replace '[^\w\s\-]',''
  $n=$n -replace '\s+','_'
  $n
}
function Ensure-CleanDir {
  param([string]$Path)
  if(Test-Path $Path){
    try{
      Get-ChildItem $Path -Force -Recurse -ErrorAction SilentlyContinue | ForEach-Object{
        try{ $_.Attributes='Normal' }catch{}
      }
      Remove-Item $Path -Force -Recurse -ErrorAction SilentlyContinue
    }catch{}
  }
  New-Item -ItemType Directory -Force -Path $Path | Out-Null
}

# ----------------------- GDI parsing ---------------------------
function Parse-Gdi {
  param([string]$GdiPath)
  $dir   = Split-Path -Parent $GdiPath
  $lines = Get-Content -LiteralPath $GdiPath
  $tracks=@()
  for($i=1;$i -lt $lines.Count;$i++){
    $line=$lines[$i].Trim()
    if(-not $line){ continue }
    # expected: <track#> <type> <startLBA> <sectorSize> <fileName> <offset?>
    $cols=$line -split '\s+'
    if($cols.Count -ge 5){
      $fileName=$cols[4]
      $full=Join-Path $dir $fileName
      $ext=[IO.Path]::GetExtension($fileName).ToLowerInvariant()
      $sectorSz=0
      try{ $sectorSz=[int]$cols[3] }catch{ $sectorSz=0 }
      $tracks += [pscustomobject]@{
        Index=$i; File=$full; Name=$fileName; Ext=$ext; SectorSz=$sectorSz
      }
    }
  }
  $tracks
}

# ----------------------- CSV helpers --------------------------
function Load-Overrides {
  param([string]$CsvPath)
  $rows=@()
  if([string]::IsNullOrWhiteSpace($CsvPath)){ return $rows }
  if(-not (Test-Path $CsvPath)){ return $rows }
  try{
    $tmp=Import-Csv -LiteralPath $CsvPath
    foreach($r in $tmp){
      $match  = if($r.PSObject.Properties.Name -contains 'Match'  -and -not [string]::IsNullOrWhiteSpace($r.Match)) {[string]$r.Match} else {""}
      $layout = if($r.PSObject.Properties.Name -contains 'Layout' -and -not [string]::IsNullOrWhiteSpace($r.Layout)) {[string]$r.Layout} else {""}
      $trim   = if($r.PSObject.Properties.Name -contains 'Trim'   -and -not [string]::IsNullOrWhiteSpace($r.Trim))   {[string]$r.Trim}   else {""}
      $isRegex=$false
      if($r.PSObject.Properties.Name -contains 'IsRegex'){
        $val = "$($r.IsRegex)"
        if($val -match '^(?i:true|yes|1)$'){ $isRegex=$true }
      }
      $maxMbVal=$null
      if($r.PSObject.Properties.Name -contains 'MaxMB' -and -not [string]::IsNullOrWhiteSpace($r.MaxMB)){
        try{ $maxMbVal=[int]$r.MaxMB }catch{}
      }
      $rows += [pscustomobject]@{
        Match=$match; IsRegex=$isRegex; Layout=$layout; Trim=$trim; MaxMB=$maxMbVal
      }
    }
  }catch{
    LogWarn "Overrides CSV parse error: $CsvPath - $($_.Exception.Message)"
  }
  $rows
}
function Apply-Overrides {
  param(
    [string]$Title,
    [object[]]$Rows=@(),
    [ref]$Layout,
    [ref]$TrimProfile,
    [ref]$MaxMB
  )
  if(-not $Rows -or $Rows.Count -eq 0){ return }
  foreach($row in $Rows){
    $hit=$false
    if($row.IsRegex){
      try{ if([regex]::IsMatch($Title,$row.Match)){ $hit=$true } }catch{}
    }else{
      if($Title -eq $row.Match){ $hit=$true }
    }
    if($hit){
      if($row.Layout -and -not [string]::IsNullOrWhiteSpace($row.Layout)){ $Layout.Value=$row.Layout }
      if($row.Trim   -and -not [string]::IsNullOrWhiteSpace($row.Trim))  { $TrimProfile.Value=$row.Trim }
      if($row.MaxMB -ne $null)                                          { $MaxMB.Value=[int]$row.MaxMB }
      return
    }
  }
}
function Load-TrimRules {
  param([string]$CsvPath)
  $rules=@()
  if([string]::IsNullOrWhiteSpace($CsvPath)){ return $rules }
  if(-not (Test-Path $CsvPath)){ return $rules }
  try{
    $rows=Import-Csv -LiteralPath $CsvPath
    foreach($r in $rows){
      $pattern=""
      if($r.PSObject.Properties.Name -contains 'Pattern' -and -not [string]::IsNullOrWhiteSpace($r.Pattern)){ $pattern=[string]$r.Pattern }
      $min=0.0
      if($r.PSObject.Properties.Name -contains 'MinSizeMB' -and -not [string]::IsNullOrWhiteSpace($r.MinSizeMB)){
        try{ $min=[double]$r.MinSizeMB }catch{}
      }
      if(-not [string]::IsNullOrWhiteSpace($pattern)){
        $rules += [pscustomobject]@{ Pattern=$pattern; MinSizeMB=$min }
      }
    }
  }catch{
    LogWarn "TrimRules CSV parse error: $CsvPath"
  }
  $rules
}

# ---------------------- File/dir hygiene ----------------------
function Clean-EmptyDirs {
  param([string]$Root)
  $again=$true
  while($again){
    $again=$false
    $dirs=Get-ChildItem -Path $Root -Recurse -Directory -ErrorAction SilentlyContinue |
      Sort-Object { $_.FullName.Length } -Descending
    foreach($d in $dirs){
      $hasFiles=Get-ChildItem -LiteralPath $d.FullName -Force -Recurse -ErrorAction SilentlyContinue |
         Where-Object { -not $_.PSIsContainer }
      if(-not $hasFiles){
        try{ Remove-Item -LiteralPath $d.FullName -Force -Recurse; $again=$true }catch{}
      }
    }
  }
}

# ---------------------- Build helpers -------------------------
function Build-ISO {
  param([string]$MkisofsExe,[string]$SourceDir,[string]$OutIso,[string]$VolName)
  $args=@("-V",$VolName,"-l","-o",$OutIso,$SourceDir)
  & $MkisofsExe @args
}
function Build-CDI {
  param([string]$Cdi4dcExe,[string]$IsoPath,[string]$OutCdi,[ValidateSet("AudioData","DataData")][string]$Layout="AudioData")
  if(-not (Test-Path $IsoPath)){ throw "CDI build canceled: ISO not found ($IsoPath)." }
  if($Layout -eq "DataData"){
    & $Cdi4dcExe $IsoPath $OutCdi -d
  }else{
    & $Cdi4dcExe $IsoPath $OutCdi
  }
}

# ---------------------- Extraction strategies -----------------
function Get-NewDriveLetters {
  # Returns a set of drive letters currently present (uppercase)
  (Get-PSDrive -PSProvider FileSystem | ForEach-Object { $_.Name.ToUpperInvariant() })
}
function Copy-From-Drive {
  param([string]$DriveLetter,[string]$Dest)
  $src = "$($DriveLetter.ToUpperInvariant()):\"
  robocopy $src $Dest /E /NFL /NDL /NJH /NJS /NP | Out-Null
  $any = Get-ChildItem -Path $Dest -Recurse -File -ErrorAction SilentlyContinue
  [bool]$any
}
function Try-OSFMount {
  param([string]$OSFMountExe,[string]$ImagePath,[string]$Dest)
  if(-not $OSFMountExe){ return $false }
  if(-not (Test-Path $ImagePath)){ return $false }
  try{
    $before = Get-NewDriveLetters
    # # chooses first free letter
    $args = @('-a','-t','file','-f', $ImagePath, '-o','ro','-m','#:')
    $p = Start-Process -FilePath $OSFMountExe -ArgumentList $args -NoNewWindow -PassThru -Wait
    if($p.ExitCode -ne 0){ return $false }
    Start-Sleep -Milliseconds 600
    $after = Get-NewDriveLetters
    $new = Compare-Object $before $after | Where-Object { $_.SideIndicator -eq '=>' } | Select-Object -ExpandProperty InputObject -ErrorAction SilentlyContinue
    foreach($letter in $new){
      if(Copy-From-Drive -DriveLetter $letter -Dest $Dest){
        # dismount this letter
        try{ Start-Process -FilePath $OSFMountExe -ArgumentList @('-d','-m',("$letter`:")) -NoNewWindow -Wait | Out-Null }catch{}
        return $true
      }else{
        try{ Start-Process -FilePath $OSFMountExe -ArgumentList @('-d','-m',("$letter`:")) -NoNewWindow -Wait | Out-Null }catch{}
      }
    }
  }catch{
    LogWarn "OSFMount failed: $($_.Exception.Message)"
  }
  return $false
}
function Try-ImDisk {
  param([string]$ImDiskExe,[string]$ImagePath,[string]$Dest)
  if(-not $ImDiskExe){ return $false }
  if(-not (Test-Path $ImagePath)){ return $false }
  try{
    $before = Get-NewDriveLetters
    $args = @('-a','-t','file','-f', $ImagePath, '-o','ro','-m','#:')
    $p = Start-Process -FilePath $ImDiskExe -ArgumentList $args -NoNewWindow -PassThru -Wait
    if($p.ExitCode -ne 0){ return $false }
    Start-Sleep -Milliseconds 600
    $after = Get-NewDriveLetters
    $new = Compare-Object $before $after | Where-Object { $_.SideIndicator -eq '=>' } | Select-Object -ExpandProperty InputObject -ErrorAction SilentlyContinue
    foreach($letter in $new){
      if(Copy-From-Drive -DriveLetter $letter -Dest $Dest){
        try{ Start-Process -FilePath $ImDiskExe -ArgumentList @('-D','-m',("$letter`:")) -NoNewWindow -Wait | Out-Null }catch{}
        return $true
      }else{
        try{ Start-Process -FilePath $ImDiskExe -ArgumentList @('-D','-m',("$letter`:")) -NoNewWindow -Wait | Out-Null }catch{}
      }
    }
  }catch{
    LogWarn "ImDisk failed: $($_.Exception.Message)"
  }
  return $false
}
function Try-bsdtar {
  param([string]$BsdtarExe,[string]$ImagePath,[string]$Dest)
  $tar = $null
  if($BsdtarExe -and (Test-Path $BsdtarExe)){ $tar = $BsdtarExe }
  else{
    try{ $tar = (Get-Command bsdtar.exe -ErrorAction Stop).Source }catch{
      try{ $tar = (Get-Command tar.exe -ErrorAction Stop).Source }catch{ $tar = $null }
    }
  }
  if(-not $tar){ return $false }
  if(-not (Test-Path $ImagePath)){ return $false }
  try{
    # Try list, then extract
    $p1 = Start-Process -FilePath $tar -ArgumentList @('-tf', $ImagePath) -NoNewWindow -PassThru -Wait
    # Some Dreamcast images are not clean POSIX tars/ISOs for libarchive; still try extract.
    $args = @('-xf', $ImagePath, '-C', $Dest)
    $p2 = Start-Process -FilePath $tar -ArgumentList $args -NoNewWindow -PassThru -Wait
    $any = Get-ChildItem -Path $Dest -Recurse -File -ErrorAction SilentlyContinue
    return [bool]$any
  }catch{
    LogWarn "bsdtar failed: $($_.Exception.Message)"
    return $false
  }
}
function Try-7z {
  param([string]$SevenExe,[string]$ImagePath,[string]$Dest)
  if(-not $SevenExe){ return $false }
  if(-not (Test-Path $ImagePath)){ return $false }
  try{
    LogInfo "7-Zip extracting: $ImagePath"
    $psi=@('x',$ImagePath,("-o{0}" -f $Dest),'-y')
    $p=Start-Process -FilePath $SevenExe -ArgumentList $psi -NoNewWindow -PassThru -Wait
    if($p.ExitCode -ne 0){ LogWarn ("7-Zip exited with code {0}" -f $p.ExitCode) }
    $any=Get-ChildItem -Path $Dest -Recurse -File -ErrorAction SilentlyContinue
    return [bool]$any
  }catch{
    LogWarn "7-Zip failed: $($_.Exception.Message)"
    return $false
  }
}
function Try-GdiTools {
  param([string]$GdiToolsPy,[string]$GdiPath,[string]$Dest)
  if(-not (Test-Path $GdiPath)){ return $false }
  # Locate python/py
  $py = $null
  try{ $py = (Get-Command python -ErrorAction Stop).Source }catch{
    try{ $py = (Get-Command py -ErrorAction Stop).Source }catch{ $py = $null }
  }
  if(-not $py){ LogWarn "Python not found for gditools.py"; return $false }

  if([string]::IsNullOrWhiteSpace($GdiToolsPy)){
    $t1 = Join-Path $Tools "gditools.py"
    $t2 = Join-Path $Tools "scripts\gditools.py"
    if(Test-Path $t2){ $GdiToolsPy=$t2 }
    elseif(Test-Path $t1){ $GdiToolsPy=$t1 }
  }
  if(-not (Test-Path $GdiToolsPy)){ LogWarn "gditools.py not found; skipping fallback."; return $false }

  try{
    LogInfo "gditools.py fallback: extracting files from $GdiPath"
    & $py $GdiToolsPy -i $GdiPath -d $Dest extract all | Out-Null
  }catch{
    LogWarn "gditools.py failed: $($_.Exception.Message)"
  }
  $any=Get-ChildItem -Path $Dest -Recurse -File -ErrorAction SilentlyContinue
  return [bool]$any
}

function Extract-TrackData {
  param(
    [pscustomobject]$DataTrack,
    [string]$GdiPath,
    [string]$ExtractDir,
    [string]$SevenExe,
    [switch]$UseGdiTools,
    [string]$GdiToolsPy,
    [switch]$AdminMount,
    [string]$Bin2IsoExe,
    [string]$Tools,
    [string]$OSFMountExe,
    [string]$ImDiskExe,
    [string]$BsdtarExe
  )

  Ensure-CleanDir -Path $ExtractDir
  $img=$DataTrack.File

  # 0) If AdminMount is on, try mounting first (most reliable for Dreamcast images)
  if($AdminMount){
    if(Try-OSFMount -OSFMountExe $OSFMountExe -ImagePath $img -Dest $ExtractDir){ return $true }
    if(Try-ImDisk  -ImDiskExe   $ImDiskExe   -ImagePath $img -Dest $ExtractDir){ return $true }
  }

  # 1) bsdtar/libarchive
  if(Try-bsdtar -BsdtarExe $BsdtarExe -ImagePath $img -Dest $ExtractDir){ return $true }

  # 2) 7-Zip (late fallback; often rejects DC ISOs as non-archives)
  if(Try-7z -SevenExe $SevenExe -ImagePath $img -Dest $ExtractDir){ return $true }

  # 3) gditools.py (final fallback if user asked for it)
  if($UseGdiTools){
    if(Try-GdiTools -GdiToolsPy $GdiToolsPy -GdiPath $GdiPath -Dest $ExtractDir){ return $true }
  }

  # 4) As an absolute last resort for *.iso only, try Windows native Mount-DiskImage
  if($AdminMount -and (Test-Path $img) -and ($DataTrack.Ext -eq '.iso')){
    try{
      LogInfo "Mounting ISO via Windows (admin required)..."
      $before = Get-NewDriveLetters
      $imgObj=Mount-DiskImage -ImagePath $img -PassThru -ErrorAction Stop
      Start-Sleep -Milliseconds 500
      $after = Get-NewDriveLetters
      $new = Compare-Object $before $after | Where-Object { $_.SideIndicator -eq '=>' } | Select-Object -ExpandProperty InputObject -ErrorAction SilentlyContinue
      foreach($letter in $new){
        if(Copy-From-Drive -DriveLetter $letter -Dest $ExtractDir){
          try{ Dismount-DiskImage -ImagePath $img | Out-Null }catch{}
          return $true
        }else{
          try{ Dismount-DiskImage -ImagePath $img | Out-Null }catch{}
        }
      }
    }catch{
      LogWarn "Windows mount failed: $($_.Exception.Message)"
    }
  }

  # optional: BIN->ISO via bin2iso, then retry bsdtar/7z (in case of raw 2352)
  if($DataTrack.Ext -eq '.bin' -and $Bin2IsoExe -and (Test-Path $Bin2IsoExe)){
    $iso2048=Join-Path (Split-Path -Parent $ExtractDir) "track_data_2048.iso"
    try{
      LogInfo "bin2iso converting: $iso2048"
      $p = Start-Process -FilePath $Bin2IsoExe -ArgumentList @($img,$iso2048) -NoNewWindow -PassThru -Wait
      if($p.ExitCode -eq 0 -and (Test-Path $iso2048)){
        if(Try-bsdtar -BsdtarExe $BsdtarExe -ImagePath $iso2048 -Dest $ExtractDir){ return $true }
        if(Try-7z -SevenExe $SevenExe -ImagePath $iso2048 -Dest $ExtractDir){ return $true }
      }else{
        LogWarn ("bin2iso exited with code {0}" -f $p.ExitCode)
      }
    }catch{
      LogWarn "bin2iso failed: $($_.Exception.Message)"
    }
  }

  return $false
}

# ---------------------- Trimming --------------------------------
function Apply-Trimming {
  param([string]$ExtractDir,[ValidateSet("None","Light","Aggressive")][string]$Profile,[object[]]$ExtraRules,[string]$FFmpegPath)
  $removed=@()
  if($Profile -eq 'None'){ return $removed }

  $rules=@()
  if($Profile -in @('Light','Aggressive')){
    $rules += [pscustomobject]@{Pattern='*.sfd'; MinSizeMB=5}
    $rules += [pscustomobject]@{Pattern='*.mpg'; MinSizeMB=5}
    $rules += [pscustomobject]@{Pattern='*.avi'; MinSizeMB=5}
    $rules += [pscustomobject]@{Pattern='*.wav'; MinSizeMB=10}
    $rules += [pscustomobject]@{Pattern='*.adp'; MinSizeMB=10}
    $rules += [pscustomobject]@{Pattern='*.bin'; MinSizeMB=100}
  }
  if($Profile -eq 'Aggressive'){
    $rules += [pscustomobject]@{Pattern='*bonus*'; MinSizeMB=0}
    $rules += [pscustomobject]@{Pattern='*demo*' ; MinSizeMB=0}
    $rules += [pscustomobject]@{Pattern='*making*';MinSizeMB=0}
    $rules += [pscustomobject]@{Pattern='*trail*'; MinSizeMB=0}
  }
  if($ExtraRules){ $rules += $ExtraRules }

  foreach($r in $rules){
    $candidates=Get-ChildItem -Path $ExtractDir -Recurse -File -Filter $r.Pattern -ErrorAction SilentlyContinue
    foreach($f in $candidates){
      $mb=[math]::Round($f.Length/1MB,2)
      if($mb -ge $r.MinSizeMB){
        try{
          try{ (Get-Item $f.FullName).Attributes='Normal' }catch{}
          Remove-Item -LiteralPath $f.FullName -Force
          $removed += ("deleted file: {0} ({1} MB)" -f $f.FullName,$mb)
        }catch{
          $removed += ("failed delete: {0} ({1} MB) - {2}" -f $f.FullName,$mb,$_.Exception.Message)
        }
      }
    }
  }

  if($Profile -eq 'Aggressive' -and -not [string]::IsNullOrWhiteSpace($FFmpegPath) -and (Test-Path $FFmpegPath)){
    $bigWavs=Get-ChildItem -Path $ExtractDir -Recurse -File -Filter *.wav -ErrorAction SilentlyContinue | Where-Object { $_.Length -gt 20MB }
    foreach($w in $bigWavs){
      $tmp=[System.IO.Path]::ChangeExtension($w.FullName,".tmp.wav")
      $psi=@('-y','-i',$w.FullName,'-ac','1','-ar','22050',$tmp)
      try{
        Start-Process -FilePath $FFmpegPath -ArgumentList $psi -NoNewWindow -Wait
        if(Test-Path $tmp){
          $oldMB=[math]::Round($w.Length/1MB,2)
          try{ (Get-Item $w.FullName).Attributes='Normal' }catch{}
          Remove-Item $w.FullName -Force
          Rename-Item -LiteralPath $tmp -NewName (Split-Path -Leaf $w.FullName)
          $newMB=[math]::Round((Get-Item $w.FullName).Length/1MB,2)
          $removed += ("downsampled: {0} {1}MB->{2}MB" -f $w.FullName,$oldMB,$newMB)
        }
      }catch{
        if(Test-Path $tmp){ Remove-Item $tmp -Force }
      }
    }
  }
  $removed
}

# ======================= ENV PREP ==============================
$seven   = Find-7z -Tools $Tools
$mkisofs = Join-Path $Tools "sys\mkisofs.exe"
$cdi4dc  = Join-Path $Tools "sys\cdi4dc.exe"
if(-not $seven){ LogWarn "7z.exe not found (we'll proceed without it)" }
Require-Path $mkisofs "ISO builder"
Require-Path $cdi4dc  "CDI builder"

# Optional tools
if([string]::IsNullOrWhiteSpace($FFmpegPath)){ $FFmpegPath = Find-Optional -Tools $Tools -Relative "sys\ffmpeg.exe" }
$Bin2Iso = Find-Optional -Tools $Tools -Relative "sys\bin2iso.exe"

# Resolve OSFMount / ImDisk / bsdtar
$OSFMountExe = Resolve-ToolPath -ExplicitPath $OSFMountExe `
  -CommonPaths @("C:\Program Files\OSFMount\OSFMount.exe","C:\Program Files\OSFMount\OSFMount.com") `
  -CmdName "OSFMount.exe"
$ImDiskExe = Resolve-ToolPath -ExplicitPath $ImDiskExe `
  -CommonPaths @((Join-Path $Tools "imdisk\imdisk64.exe"),(Join-Path $Tools "imdisk\imdisk.exe"),(Join-Path $Tools "ImDisk.bat")) `
  -CmdName "imdisk.exe"
$BsdtarExe = Resolve-ToolPath -ExplicitPath $BsdtarExe `
  -CommonPaths @((Join-Path $Tools "bsdtar\bsdtar.exe"),(Join-Path $Tools "bsdtar.exe")) `
  -CmdName "bsdtar.exe"

$CheatsDir = Detect-CheatsFolder -ToolsRoot $Tools
$CBTool    = Find-Optional -Tools $Tools -Relative "sys\CodeBreaker_and_CBLoader.exe"

New-Item -ItemType Directory -Force -Path $OutRoot | Out-Null

if($UseGdiTools -and [string]::IsNullOrWhiteSpace($GdiToolsPy)){
  $t1=Join-Path $Tools "gditools.py"
  $t2=Join-Path $Tools "scripts\gditools.py"
  if(Test-Path $t2){ $GdiToolsPy=$t2 } elseif(Test-Path $t1){ $GdiToolsPy=$t1 }
}
if($UseGdiTools){ LogInfo ("gditools.py at: {0}" -f $GdiToolsPy) }

$Overrides      = Load-Overrides -CsvPath $OverridesCsv
$ExtraTrimRules = Load-TrimRules -CsvPath $TrimRulesCsv
$Summary        = [System.Collections.Generic.List[object]]::new()

$log = Join-Path $OutRoot ("convert_log_{0}.txt" -f (Get-Date -Format "yyyyMMdd_HHmmss"))
LogInfo ("Found tools: mkisofs=$mkisofs | cdi4dc=$cdi4dc | 7z=$($seven??'<none>')")
if($Bin2Iso){    LogInfo "Optional: bin2iso=$Bin2Iso" }
if($FFmpegPath){ LogInfo "Optional: ffmpeg=$FFmpegPath" }
if($OSFMountExe){LogInfo "Optional: OSFMount=$OSFMountExe" }
if($ImDiskExe){  LogInfo "Optional: ImDisk=$ImDiskExe" }
if($BsdtarExe){  LogInfo "Optional: bsdtar=$BsdtarExe" }
LogInfo "GameRoot: $GameRoot  OutRoot: $OutRoot  Layout: $Layout  DoIt=$($DoIt.IsPresent)" | Tee-Object -FilePath $log -Append

# ======================= DISCOVERY =============================
$gameDirs = Get-ChildItem -Path $GameRoot -Directory -Recurse -ErrorAction SilentlyContinue |
  Where-Object { Get-ChildItem -Path $_.FullName -File -Filter *.gdi -ErrorAction SilentlyContinue } |
  Sort-Object FullName

if(-not $gameDirs){
  LogWarn "No GDI titles found under $GameRoot"
  exit 0
}

$built=0;$skipped=0;$errors=0

foreach($dir in $gameDirs){
  $gdis=Get-ChildItem -Path $dir.FullName -File -Filter *.gdi -ErrorAction SilentlyContinue
  foreach($g in $gdis){

    $title=Normalize-Title $dir.Name
    $work =Join-Path $OutRoot ("work_{0}" -f $title)
    $extractDir=Join-Path $work "iso_extract"
    $isoOut=Join-Path $work "data.iso"
    $outName=$title
    $cdiOut=Join-Path $OutRoot ("{0}.cdi" -f $outName)

    $effLayout=$Layout; $effTrimProfile=$TrimProfile; $effMaxMB=$MaxMB
    Apply-Overrides -Title $title -Rows $Overrides -Layout ([ref]$effLayout) -TrimProfile ([ref]$effTrimProfile) -MaxMB ([ref]$effMaxMB)
    if($effLayout -ne $Layout -or $effTrimProfile -ne $TrimProfile -or $effMaxMB -ne $MaxMB){
      LogInfo "  Overrides -> Layout=$effLayout Trim=$effTrimProfile MaxMB=$effMaxMB"
    }

    LogInfo "-------------------------------------------------------------" | Tee-Object -FilePath $log -Append
    LogInfo ("TITLE: {0}" -f $title) | Tee-Object -FilePath $log -Append
    LogInfo ("  GDI: {0}" -f $g.FullName) | Tee-Object -FilePath $log -Append
    LogInfo ("  Work: {0}" -f $work) | Tee-Object -FilePath $log -Append

    if(-not $DoIt){
      LogInfo "  (DRY RUN) would process this title."
      $Summary.Add([pscustomobject]@{ Title=$title; Gdi=$g.FullName; Layout=$effLayout; Trim=$effTrimProfile; MaxMB=$effMaxMB; OutputCDI=""; SizeMB=0; Trimmed=$false; Status="DryRun" })
      $skipped++; continue
    }

    try{
      New-Item -ItemType Directory -Force -Path $work | Out-Null

      $tracks=Parse-Gdi -GdiPath $g.FullName
      $dataTrack = $tracks | Where-Object { $_.SectorSz -eq 2048 -and ($_.Ext -in @('.iso','.bin')) } | Select-Object -First 1
      if(-not $dataTrack){ $dataTrack = $tracks | Where-Object { $_.Ext -in @('.iso','.bin') } | Select-Object -First 1 }
      if(-not $dataTrack){
        LogWarn "  SKIP: No data track (.iso/.bin) referenced by GDI."
        $Summary.Add([pscustomobject]@{ Title=$title; Gdi=$g.FullName; Layout=$effLayout; Trim=$effTrimProfile; MaxMB=$effMaxMB; OutputCDI=""; SizeMB=0; Trimmed=$false; Status="NoDataTrack" })
        $skipped++; continue
      }

      LogInfo ("  Using data track: {0} ({1} bytes/sector)" -f $dataTrack.Name,$dataTrack.SectorSz)

      $ok = Extract-TrackData `
        -DataTrack $dataTrack `
        -GdiPath   $g.FullName `
        -ExtractDir $extractDir `
        -SevenExe   $seven `
        -UseGdiTools:$UseGdiTools `
        -GdiToolsPy $GdiToolsPy `
        -AdminMount:$AdminMount `
        -Bin2IsoExe $Bin2Iso `
        -Tools      $Tools `
        -OSFMountExe $OSFMountExe `
        -ImDiskExe   $ImDiskExe `
        -BsdtarExe   $BsdtarExe

      $haveFiles = [bool](Get-ChildItem -Path $extractDir -Recurse -File -ErrorAction SilentlyContinue)
      if(-not ($ok -and $haveFiles)){
        LogWarn "  SKIP/ERROR: Data extraction yielded no files."
        $Summary.Add([pscustomobject]@{ Title=$title; Gdi=$g.FullName; Layout=$effLayout; Trim=$effTrimProfile; MaxMB=$effMaxMB; OutputCDI=""; SizeMB=0; Trimmed=$false; Status="ExtractFailed" })
        $skipped++; continue
      }

      # Strip junk
      Get-ChildItem -Path $extractDir -Recurse -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -in @('desktop.ini','Thumbs.db') } |
        ForEach-Object { try { (Get-Item $_.FullName).Attributes='Normal'; Remove-Item -LiteralPath $_.FullName -Force } catch{} }
      Clean-EmptyDirs -Root $extractDir

      # Build ISO
      $vol = ($title.Substring(0, [Math]::Min(31, $title.Length)))
      LogInfo ("  Building ISO -> {0}" -f $isoOut)
      Build-ISO -MkisofsExe $mkisofs -SourceDir $extractDir -OutIso $isoOut -VolName $vol

      if(-not (Test-Path $isoOut)){
        LogWarn "  ISO build produced no file; skipping CDI."
        $Summary.Add([pscustomobject]@{ Title=$title; Gdi=$g.FullName; Layout=$effLayout; Trim=$effTrimProfile; MaxMB=$effMaxMB; OutputCDI=""; SizeMB=0; Trimmed=$false; Status="IsoBuildFailed" })
        $skipped++; continue
      }

      LogInfo ("  Building CDI ({0}) -> {1}" -f $effLayout,$cdiOut)
      Build-CDI -Cdi4dcExe $cdi4dc -IsoPath $isoOut -OutCdi $cdiOut -Layout $effLayout

      if(-not (Test-Path $cdiOut)){ throw "CDI build failed: output not found ($cdiOut)." }

      $fi = Get-Item -LiteralPath $cdiOut
      $mb = [math]::Round($fi.Length/1MB,2)
      LogInfo ("  Done. CDI size = {0} MB" -f $mb) | Tee-Object -FilePath $log -Append

      $Summary.Add([pscustomobject]@{ Title=$title; Gdi=$g.FullName; Layout=$effLayout; Trim=$effTrimProfile; MaxMB=$effMaxMB; OutputCDI=$cdiOut; SizeMB=$mb; Trimmed=$false; Status="Built" })

      if($mb -gt $effMaxMB -and $effTrimProfile -ne 'None'){
        LogWarn ("  WARN: {0} MB exceeds cap {1} MB -> applying TrimProfile={2}..." -f $mb,$effMaxMB,$effTrimProfile)
        $changes=Apply-Trimming -ExtractDir $extractDir -Profile $effTrimProfile -ExtraRules $ExtraTrimRules -FFmpegPath $FFmpegPath
        if($changes -and $changes.Count -gt 0){
          "  Trimming changes:" | Out-File -FilePath $log -Append
          $changes | ForEach-Object { "    $_" | Out-File -FilePath $log -Append }

          $isoTrim=Join-Path $work "data_trimmed.iso"
          LogInfo "  Rebuilding ISO (trimmed) -> $isoTrim"
          Build-ISO -MkisofsExe $mkisofs -SourceDir $extractDir -OutIso $isoTrim -VolName $vol

          if(Test-Path $isoTrim){
            $cdiTrim=Join-Path $OutRoot ("{0}_trimmed.cdi" -f $outName)
            LogInfo "  Building CDI (trimmed) -> $cdiTrim"
            Build-CDI -Cdi4dcExe $cdi4dc -IsoPath $isoTrim -OutCdi $cdiTrim -Layout $effLayout
            if(Test-Path $cdiTrim){
              $fi2=Get-Item $cdiTrim; $mb2=[math]::Round($fi2.Length/1MB,2)
              LogInfo ("  Trimmed CDI size = {0} MB" -f $mb2) | Tee-Object -FilePath $log -Append
              $Summary.Add([pscustomobject]@{ Title="$title (trimmed)"; Gdi=$g.FullName; Layout=$effLayout; Trim=$effTrimProfile; MaxMB=$effMaxMB; OutputCDI=$cdiTrim; SizeMB=$mb2; Trimmed=$true; Status="Built" })
            } else {
              LogWarn "  Trimmed CDI build produced no file."
            }
          } else {
            LogWarn "  Trimmed ISO build produced no file; skipping trimmed CDI."
          }
        } else {
          $msg="  NOTE: No trimming changes were applied (rules produced no matches)."
          LogInfo $msg; $msg | Out-File -FilePath $log -Append
        }
      }

      $built++
    }catch{
      $errors++; LogErr ("  ERROR: {0}" -f $_.Exception.Message)
      $Summary.Add([pscustomobject]@{ Title=$title; Gdi=$g.FullName; Layout=$effLayout; Trim=$effTrimProfile; MaxMB=$effMaxMB; OutputCDI=""; SizeMB=0; Trimmed=$false; Status="Error" })
      continue
    }
  }
}

# ---------------------- Summary / extras -----------------------
if(-not [string]::IsNullOrWhiteSpace($SummaryCsv)){
  try{
    $dir=Split-Path -Parent $SummaryCsv
    if($dir){ New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $Summary | Export-Csv -NoTypeInformation -LiteralPath $SummaryCsv -Encoding UTF8
    LogInfo "Summary CSV written to $SummaryCsv"
  }catch{
    LogWarn "Could not write summary CSV ($SummaryCsv): $($_.Exception.Message)"
  }
}

if($CheatsDir -and $CBTool){
  $cbOut=Join-Path $OutRoot "codebreaker_cheats"
  if(-not (Test-Path $cbOut)){ New-Item -ItemType Directory -Force -Path $cbOut | Out-Null }
  try{ Copy-Item -Path (Join-Path $CheatsDir "*") -Destination $cbOut -Recurse -Force -ErrorAction SilentlyContinue }catch{}
}

LogInfo ("All done. Built: {0}  Skipped: {1}  Errors: {2}. Log: {3}" -f $built,$skipped,$errors,$log)
# End of mastergdi2cdi.ps1
