<#
.SYNOPSIS
    Converts a simple single-source FCPXML timeline into an FFmpeg trim/concat command.

.DESCRIPTION
    Reads enabled asset-clip elements directly under the sequence spine, uses their
    rational source start/duration values, trims the selected video and every audio
    stream from one supplied input file, and concatenates the retained segments.

    The script defaults to the user's HEVC NVENC settings. It prints a PowerShell-
    runnable FFmpeg command and only starts encoding when -Execute is supplied.

    Subtitle streams are deliberately not copied because their original timestamps
    would no longer match the edited timeline. Attachments are copied when present.

.PARAMETER XmlPath
    Path to the FCPXML export from DaVinci Resolve.

.PARAMETER InputFile
    Source media file to trim. This is supplied explicitly rather than relying on
    the media path embedded in FCPXML.

.PARAMETER OutputFile
    Output path. Defaults to '<input-name>-cut.mkv' beside the source file.

.PARAMETER Execute
    Execute FFmpeg after printing the generated command.

.PARAMETER FfmpegPath
    FFmpeg executable or path. Defaults to 'ffmpeg' from PATH.

.PARAMETER FfprobePath
    FFprobe executable or path. Defaults to 'ffprobe' from PATH.

.PARAMETER Encoder
    Video encoder. Defaults to hevc_nvenc. libx265 and libsvtav1 use -Preset and -Cq
    as their preset and CRF quality settings.

.PARAMETER Preset
    Encoder preset. Defaults to p6.

.PARAMETER Cq
    Constant-quality target. For NVENC this is the CQ value; for libx265 and
    libsvtav1 this is the CRF value. Defaults to 27.

.PARAMETER Gpu
    NVENC GPU index. Defaults to 0.

.PARAMETER PixelFormat
    Output pixel format. Defaults to yuv420p. Use p010le for a compatible 10-bit
    HEVC workflow when the source and encoder settings support it.

.PARAMETER AudioCodec
    Audio encoder. Defaults to aac.

.PARAMETER AudioBitrate
    Audio bitrate per output audio stream. Defaults to 192k.

.PARAMETER Overwrite
    Allow FFmpeg to overwrite an existing output file. Without this switch, -n is used.

.EXAMPLE
    .\Convert-FcpxmlToFfmpeg.ps1 -XmlPath .\Info.fcpxml -InputFile .\input.mp4

.EXAMPLE
    .\Convert-FcpxmlToFfmpeg.ps1 -XmlPath .\Info.fcpxml -InputFile .\input.mp4 -Execute

.EXAMPLE
    .\Convert-FcpxmlToFfmpeg.ps1 -XmlPath .\Info.fcpxml -InputFile .\input.mkv `
        -OutputFile .\edited.mkv -Cq 24 -Execute
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [ValidateNotNullOrEmpty()]
  [string]$XmlPath,

  [Parameter(Mandatory = $true)]
  [ValidateNotNullOrEmpty()]
  [string]$InputFile,

  [string]$OutputFile,
  [switch]$Execute,
  [string]$FfmpegPath,
  [string]$FfprobePath,
  [string]$Encoder = 'hevc_nvenc',
  [string]$Preset = 'p6',
  [ValidateRange(0, 63)]
  [int]$Cq = 27,
  [ValidateRange(0, 16)]
  [int]$Gpu = 0,
  [string]$PixelFormat = 'yuv420p',
  [string]$AudioCodec = 'aac',
  [string]$AudioBitrate = '192k',
  [switch]$Overwrite
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if (-not $PSBoundParameters.ContainsKey('FfmpegPath')) {
  $FfmpegPath = & "$PSScriptRoot\ffmpeg-find.ps1" -Executable ffmpeg
}

if (-not $PSBoundParameters.ContainsKey('FfprobePath')) {
  $FfprobePath = & "$PSScriptRoot\ffmpeg-find.ps1" -Executable ffprobe
}

function ConvertFrom-FcpxmlTime {
  <#
    .SYNOPSIS
        Converts an FCPXML rational time string into a high-precision decimal number.
    .DESCRIPTION
        Supports values such as '1001/24000s', '3/2s', and integer seconds.
    .PARAMETER Value
        FCPXML time expression ending in 's'.
    .OUTPUTS
        System.Decimal
    #>
  param([Parameter(Mandatory)][string]$Value)

  $text = $Value.Trim()
  if ($text.EndsWith('s', [StringComparison]::OrdinalIgnoreCase)) {
    $text = $text.Substring(0, $text.Length - 1)
  }

  if ($text -match '^([+-]?\d+)/([+-]?\d+)$') {
    $numerator = [decimal]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture)
    $denominator = [decimal]::Parse($Matches[2], [Globalization.CultureInfo]::InvariantCulture)
    if ($denominator -eq 0) { throw "Invalid zero denominator in FCPXML time '$Value'." }
    return ($numerator / $denominator)
  }

  return [decimal]::Parse($text, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture)
}

function ConvertTo-FfmpegTime {
  <#
    .SYNOPSIS
        Formats a decimal number of seconds for an FFmpeg filter expression.
    .DESCRIPTION
        Uses invariant culture and sufficient decimal places to represent FCPXML
        rational timestamps without locale-dependent commas or short rounding.
    .PARAMETER Seconds
        Time in seconds.
    .OUTPUTS
        System.String
    #>
  param([Parameter(Mandatory)][decimal]$Seconds)

  return $Seconds.ToString('0.############################', [Globalization.CultureInfo]::InvariantCulture)
}

function ConvertTo-PowerShellLiteral {
  <#
    .SYNOPSIS
        Quotes a value as a PowerShell single-quoted string literal.
    .PARAMETER Value
        Argument value to quote.
    .OUTPUTS
        System.String
    #>
  param([AllowEmptyString()][string]$Value)

  return "'" + $Value.Replace("'", "''") + "'"
}

function Get-StreamProbe {
  <#
    .SYNOPSIS
        Retrieves stream metadata from a media file using FFprobe.
    .PARAMETER Path
        Source media path.
    .PARAMETER ProbeExecutable
        FFprobe executable or path.
    .OUTPUTS
        PSCustomObject containing the FFprobe JSON result.
    #>
  param(
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][string]$ProbeExecutable
  )

  $probeOutput = & $ProbeExecutable -v error -show_streams -of json $Path 2>&1
  if ($LASTEXITCODE -ne 0) {
    throw "FFprobe failed for '$Path': $($probeOutput -join [Environment]::NewLine)"
  }

  $json = $probeOutput -join [Environment]::NewLine
  return ($json | ConvertFrom-Json)
}

function New-FilterSplit {
  <#
    .SYNOPSIS
        Builds a split/asplit filter expression for one input stream.
    .DESCRIPTION
        Produces one uniquely named output pad per retained timeline segment so the
        same decoded input stream can feed every trim operation.
    .PARAMETER InputLabel
        FFmpeg input pad, for example '[0:0]'.
    .PARAMETER SegmentCount
        Number of timeline segments.
    .PARAMETER FilterName
        'split' for video or 'asplit' for audio.
    .PARAMETER LabelPrefix
        Prefix used to create unique output pad labels.
    .OUTPUTS
        PSCustomObject with the filter expression and generated labels.
    #>
  param(
    [Parameter(Mandatory)][string]$InputLabel,
    [Parameter(Mandatory)][int]$SegmentCount,
    [Parameter(Mandatory)][ValidateSet('split', 'asplit')][string]$FilterName,
    [Parameter(Mandatory)][string]$LabelPrefix
  )

  $labels = for ($i = 0; $i -lt $SegmentCount; $i++) { "${LabelPrefix}${i}" }
  $labelText = ($labels | ForEach-Object { "[$_]" }) -join ''
  return [pscustomobject]@{
    Expression = "${InputLabel}${FilterName}=${SegmentCount}${labelText}"
    Labels     = @($labels)
  }
}

# Validate paths and resolve them to absolute paths.
$resolvedXml = (Resolve-Path -LiteralPath $XmlPath).Path
$resolvedInput = (Resolve-Path -LiteralPath $InputFile).Path
if (-not (Test-Path -LiteralPath $resolvedXml -PathType Leaf)) { throw "FCPXML file not found: $XmlPath" }
if (-not (Test-Path -LiteralPath $resolvedInput -PathType Leaf)) { throw "Input file not found: $InputFile" }

if ([string]::IsNullOrWhiteSpace($OutputFile)) {
  $inputDirectory = Split-Path -Parent $resolvedInput
  $inputBaseName = [IO.Path]::GetFileNameWithoutExtension($resolvedInput)
  $OutputFile = Join-Path $inputDirectory "$inputBaseName-cut.mkv"
}
$resolvedOutput = [IO.Path]::GetFullPath($OutputFile)
if ([string]::Equals($resolvedInput, $resolvedOutput, [StringComparison]::OrdinalIgnoreCase)) {
  throw 'OutputFile must not be the same as InputFile.'
}

# Load FCPXML and find the primary sequence/spine.
$xmlDocument = [Xml.XmlDocument]::new()
$xmlDocument.XmlResolver = $null
$xmlDocument.Load($resolvedXml)
if ($xmlDocument.DocumentElement.LocalName -ne 'fcpxml') {
  throw 'The supplied XML does not have an fcpxml document element.'
}

$sequence = $xmlDocument.SelectSingleNode("//*[local-name()='sequence']")
if ($null -eq $sequence) { throw 'No sequence element was found in the FCPXML file.' }
$spine = $sequence.SelectSingleNode("./*[local-name()='spine']")
if ($null -eq $spine) { throw 'The sequence does not contain a spine.' }

# This first implementation intentionally handles the common Resolve export shape:
# a single-source timeline made from asset-clip elements directly on the primary spine.
$unsupported = @($spine.ChildNodes | Where-Object {
    $_.NodeType -eq [Xml.XmlNodeType]::Element -and $_.LocalName -ne 'asset-clip'
  })
if ($unsupported.Count -gt 0) {
  $names = ($unsupported | ForEach-Object { $_.LocalName } | Select-Object -Unique) -join ', '
  throw "Unsupported direct spine element(s): $names. This script currently supports asset-clip-only spines; nested clips, gaps, transitions and compound clips need additional handling."
}

$clips = @()
foreach ($clip in $spine.SelectNodes("./*[local-name()='asset-clip']")) {
  if ($clip.GetAttribute('enabled') -eq '0') { continue }
  $startText = $clip.GetAttribute('start')
  $durationText = $clip.GetAttribute('duration')
  if ([string]::IsNullOrWhiteSpace($startText) -or [string]::IsNullOrWhiteSpace($durationText)) {
    throw "An enabled asset-clip is missing its start or duration attribute. Clip ref: $($clip.GetAttribute('ref'))"
  }

  $start = ConvertFrom-FcpxmlTime -Value $startText
  $duration = ConvertFrom-FcpxmlTime -Value $durationText
  if ($start -lt 0 -or $duration -le 0) {
    throw "Invalid clip range: start='$startText', duration='$durationText'."
  }

  $clips += [pscustomobject]@{
    Start        = $start
    Duration     = $duration
    StartText    = ConvertTo-FfmpegTime -Seconds $start
    DurationText = ConvertTo-FfmpegTime -Seconds $duration
    Ref          = $clip.GetAttribute('ref')
  }
}

if ($clips.Count -eq 0) { throw 'No enabled asset-clip segments were found on the sequence spine.' }

# Probe the supplied source file and select the first non-attached-picture video stream.
if (-not $PSBoundParameters.ContainsKey('FfprobePath')) {
  $FfprobePath = & "$PSScriptRoot\ffmpeg-find.ps1" -Executable ffprobe
}
$probe = Get-StreamProbe -Path $resolvedInput -ProbeExecutable $FfprobePath
$videoStream = @($probe.streams | Where-Object {
    $_.codec_type -eq 'video' -and (-not $_.disposition.attached_pic)
  } | Select-Object -First 1)
if ($videoStream.Count -eq 0) { throw 'No ordinary video stream was found in the supplied input file.' }
$videoIndex = [int]$videoStream[0].index
$audioStreams = @($probe.streams | Where-Object { $_.codec_type -eq 'audio' } | Sort-Object index)
$attachmentStreams = @($probe.streams | Where-Object { $_.codec_type -eq 'attachment' })
$subtitleStreams = @($probe.streams | Where-Object { $_.codec_type -eq 'subtitle' })

$segmentCount = $clips.Count
$filterParts = [System.Collections.Generic.List[string]]::new()

# Split video once, then trim each branch to the source range from FCPXML.
$videoSplit = New-FilterSplit -InputLabel "[0:$videoIndex]" -SegmentCount $segmentCount -FilterName 'split' -LabelPrefix 'vsrc'
$filterParts.Add($videoSplit.Expression)
$videoTrimLabels = @()
for ($i = 0; $i -lt $segmentCount; $i++) {
  $outLabel = "v$i"
  $videoTrimLabels += $outLabel
  $filterParts.Add("[$($videoSplit.Labels[$i])]setpts=PTS-STARTPTS,trim=start=$($clips[$i].StartText):duration=$($clips[$i].DurationText),setpts=PTS-STARTPTS[$outLabel]")
}
$videoConcatInputs = ($videoTrimLabels | ForEach-Object { "[$_]" }) -join ''
$filterParts.Add("${videoConcatInputs}concat=n=$segmentCount`:v=1`:a=0[vout]")

# Build one independently concatenated output for each source audio stream.
$audioOutputLabels = @()
for ($audioNumber = 0; $audioNumber -lt $audioStreams.Count; $audioNumber++) {
  $audioIndex = [int]$audioStreams[$audioNumber].index
  $audioSplit = New-FilterSplit -InputLabel "[0:$audioIndex]" -SegmentCount $segmentCount -FilterName 'asplit' -LabelPrefix "asrc${audioNumber}_"
  $filterParts.Add($audioSplit.Expression)

  $audioTrimLabels = @()
  for ($i = 0; $i -lt $segmentCount; $i++) {
    $outLabel = "a${audioNumber}_$i"
    $audioTrimLabels += $outLabel
    # aresample first_pts=0 aligns streams with a non-zero initial timestamp to
    # the media timeline before applying the same source-time cuts as the video.
    $filterParts.Add("[$($audioSplit.Labels[$i])]aresample=async=1:first_pts=0,atrim=start=$($clips[$i].StartText):duration=$($clips[$i].DurationText),asetpts=PTS-STARTPTS[$outLabel]")
  }

  $audioConcatInputs = ($audioTrimLabels | ForEach-Object { "[$_]" }) -join ''
  $audioOutLabel = "aout$audioNumber"
  $audioOutputLabels += $audioOutLabel
  $filterParts.Add("${audioConcatInputs}concat=n=$segmentCount`:v=0`:a=1[$audioOutLabel]")
}

$filterComplex = $filterParts -join ';'

# Assemble FFmpeg arguments. Use argument arrays for execution so paths with spaces
# and special characters are passed safely without invoking a shell parser.
$ffmpegArgs = [System.Collections.Generic.List[string]]::new()
$ffmpegArgs.Add('-hide_banner')
if ($Overwrite) { $ffmpegArgs.Add('-y') } else { $ffmpegArgs.Add('-n') }
$ffmpegArgs.Add('-i'); $ffmpegArgs.Add($resolvedInput)
$ffmpegArgs.Add('-filter_complex'); $ffmpegArgs.Add($filterComplex)
$ffmpegArgs.Add('-map'); $ffmpegArgs.Add('[vout]')
foreach ($audioLabel in $audioOutputLabels) {
  $ffmpegArgs.Add('-map'); $ffmpegArgs.Add("[$audioLabel]")
}
if ($attachmentStreams.Count -gt 0) {
  $ffmpegArgs.Add('-map'); $ffmpegArgs.Add('0:t?')
}
$ffmpegArgs.Add('-map_metadata'); $ffmpegArgs.Add('0')
$ffmpegArgs.Add('-map_chapters'); $ffmpegArgs.Add('-1')
$ffmpegArgs.Add('-c:v'); $ffmpegArgs.Add($Encoder)
if ($Encoder -eq 'hevc_nvenc' -or $Encoder -eq 'h264_nvenc' -or $Encoder -eq 'av1_nvenc') {
  if ($Cq -gt 51) { throw 'NVENC Cq must be between 0 and 51.' }
  $ffmpegArgs.Add('-preset'); $ffmpegArgs.Add($Preset)
  $ffmpegArgs.Add('-rc'); $ffmpegArgs.Add('vbr')
  $ffmpegArgs.Add('-cq'); $ffmpegArgs.Add([string]$Cq)
  $ffmpegArgs.Add('-b:v'); $ffmpegArgs.Add('0')
  $ffmpegArgs.Add('-gpu'); $ffmpegArgs.Add([string]$Gpu)
}
elseif ($Encoder -eq 'libx265' -or $Encoder -eq 'libsvtav1') {
  $ffmpegArgs.Add('-preset'); $ffmpegArgs.Add($Preset)
  $ffmpegArgs.Add('-crf'); $ffmpegArgs.Add([string]$Cq)
}
$ffmpegArgs.Add('-pix_fmt'); $ffmpegArgs.Add($PixelFormat)
if ($audioOutputLabels.Count -gt 0) {
  $ffmpegArgs.Add('-c:a'); $ffmpegArgs.Add($AudioCodec)
  $ffmpegArgs.Add('-b:a'); $ffmpegArgs.Add($AudioBitrate)
}
if ($attachmentStreams.Count -gt 0) {
  $ffmpegArgs.Add('-c:t'); $ffmpegArgs.Add('copy')
}
$ffmpegArgs.Add($resolvedOutput)

# Print a PowerShell command that can be copied and run independently.
$displayParts = @((ConvertTo-PowerShellLiteral -Value $FfmpegPath))
foreach ($argument in $ffmpegArgs) {
  $displayParts += ConvertTo-PowerShellLiteral -Value $argument
}
$displayCommand = '& ' + ($displayParts -join ' ')

$totalDuration = ($clips | Measure-Object -Property Duration -Sum).Sum
Write-Host ''
Write-Host "FCPXML segments : $segmentCount"
Write-Host "Source video    : $resolvedInput"
Write-Host "Video stream    : $videoIndex ($($videoStream[0].codec_name))"
Write-Host "Audio streams   : $($audioStreams.Count)"
Write-Host "Subtitle streams: $($subtitleStreams.Count) (not copied; timestamps need retiming)"
Write-Host "Attachments     : $($attachmentStreams.Count)"
Write-Host "Output duration : $([math]::Round([double]$totalDuration, 6)) seconds (sum of FCPXML segment durations)"
Write-Host "Output file     : $resolvedOutput"
if ($subtitleStreams.Count -gt 0) {
  Write-Warning 'Subtitle streams are omitted because copying them unchanged would leave incorrect timestamps after cutting and concatenation.'
}
Write-Host ''
Write-Host 'Generated FFmpeg command:' -ForegroundColor Cyan
Write-Host $displayCommand
Write-Host ''

if ($Execute) {
  Write-Host 'Starting FFmpeg...' -ForegroundColor Green
  & $FfmpegPath @ffmpegArgs
  $ffmpegExitCode = $LASTEXITCODE
  if ($ffmpegExitCode -ne 0) {
    throw "FFmpeg exited with code $ffmpegExitCode."
  }
  Write-Host "Encoding completed: $resolvedOutput" -ForegroundColor Green
}
else {
  Write-Host 'Command only: encoding was not started. Add -Execute to run it.' -ForegroundColor Yellow
}
