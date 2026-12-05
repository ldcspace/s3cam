# 把视频转成 JPEG 序列（PC 端）
#
# 用途：当设备上视频解码失败（日志里 AVFoundationErrorDomain -11800）时，
# 用这个脚本在电脑上把视频展开成帧序列，直接放进手机，完全不依赖设备解码能力。
#
# 用法：
#   .\make_frames.ps1 -Input D:\path\to\video.mp4
#   .\make_frames.ps1 -Input video.mp4 -OutDir .\VCamFrames -Width 720 -Fps 30
#
# 产出：<OutDir>\00000.jpg 00001.jpg ...
# 把整个目录拷到手机的 /var/mobile/Media/VCamFrames/（用 Filza、SSH 或爱思助手都行）
# 插件会优先读这个外部目录，检测到有帧就不再去解码视频。

param(
    [Parameter(Mandatory = $true)]
    [string]$Input,

    [string]$OutDir = ".\VCamFrames",

    # 720 宽对采集侧够用；竖屏 1080x1920 会变成 720x1280
    [int]$Width = 720,

    # 必须与相机采集帧率一致，否则会出现重复帧
    [double]$Fps = 30,

    # JPEG 质量 2..31，数字越小越清晰、文件越大
    [int]$Quality = 3
)

$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $Input)) {
    throw "找不到输入文件: $Input"
}

$ffmpeg = Get-Command ffmpeg -ErrorAction SilentlyContinue
if (-not $ffmpeg) {
    throw "PATH 里没有 ffmpeg。先装一份（winget install Gyan.FFmpeg）再跑。"
}

if (Test-Path -LiteralPath $OutDir) {
    Write-Host "清空已有序列: $OutDir"
    Get-ChildItem -LiteralPath $OutDir -Filter *.jpg | Remove-Item -Force
} else {
    New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
}

$pattern = Join-Path $OutDir '%05d.jpg'
Write-Host "转换中: $Input -> $OutDir (${Width}w, ${Fps}fps, q=$Quality)"

# -2 保持宽高比且取偶数（JPEG 对奇数尺寸不友好）
& ffmpeg -y -v warning -i $Input `
    -vf "fps=$Fps,scale=${Width}:-2" `
    -q:v $Quality `
    $pattern

if ($LASTEXITCODE -ne 0) {
    throw "ffmpeg 退出码 $LASTEXITCODE"
}

$frames = Get-ChildItem -LiteralPath $OutDir -Filter *.jpg
$total = ($frames | Measure-Object -Property Length -Sum).Sum
Write-Host ""
Write-Host ("完成：{0} 帧，共 {1:N1} MB" -f $frames.Count, ($total / 1MB))
Write-Host ""
Write-Host "下一步：把 $OutDir 整个目录拷到手机的 /var/mobile/Media/VCamFrames/"
Write-Host "       插件检测到外部序列后会优先使用，不再尝试解码视频。"
