# Handy 日本語セットのインストーラー
# 「インストール.bat」から起動される。手でも次の形で動かせる:
#   powershell -NoProfile -ExecutionPolicy Bypass -File install.ps1
# 試験用の引数（ふだんは使わない）:
#   -DryRun        何も入れない・止めない・起動しない。-DataDir に渡した「設定のコピー」にだけ書く（本物の設定の場所は拒否する）
#   -DataDir       Handy の設定フォルダ（既定 %APPDATA%\com.pais.handy）
#   -ApiKey        AI 補正の API キー（-DryRun の時に質問の代わりに使う）
#   -DownloadOnly  Handy のダウンロードと確認だけ行って終わる
param(
    [switch]$DryRun,
    [string]$DataDir = '',
    [string]$ApiKey = '',
    [switch]$DownloadOnly
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'   # PowerShell 5.1 はこれが無いとダウンロードが極端に遅い
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$Title          = 'Handy 日本語セット'
$HereDir        = Split-Path -Parent $MyInvocation.MyCommand.Path
$PromptFile     = Join-Path $HereDir 'prompt_ja.txt'
$RealDataDir    = Join-Path $env:APPDATA 'com.pais.handy'
$WorkDir        = Join-Path $env:TEMP 'handy-ja-setup'

# 入れる Handy は、作者が確かめた版に固定する（新しい版は、確かめてからここを書き換える）
$HandyVersion   = '0.10.2'
$SetupName      = 'Handy_0.10.2_x64-setup.exe'
$SetupUrl       = 'https://github.com/cjpais/Handy/releases/download/v0.10.2/Handy_0.10.2_x64-setup.exe'
$SetupSha256    = '2BA683434110FBDA3EA68E244FE2AE2D49FA639B8A2D46790BEC67E57C6E280C'
$SignerName     = 'YNYNG LLC'                       # Handy の公式の電子署名の名義
$MinVersion     = [version]'0.10.0'                 # これより古い Handy には設定を書かない（項目名が違う）
$AnthropicBase  = 'https://api.anthropic.com/v1'
$AiModel        = 'claude-haiku-5-5'
$PromptId       = 'ja_cleanup_glossary'
$PromptName     = '日本語補正（用語集つき）'

if (-not $DataDir) { $DataDir = $RealDataDir }
$script:HandyStopped = $false
$script:HandyExe = $null
$SettingsFile = Join-Path $DataDir 'settings_store.json'

function Write-Step([string]$text) {
    Write-Host ''
    Write-Host "■ $text" -ForegroundColor Cyan
}

# 画面の手前に出すメッセージ。-DryRun では画面を出さず、既定の答えを返す
function Show-Msg([string]$text, [string]$buttons = 'OK', [string]$icon = 'Information', [string]$dryAnswer = 'OK') {
    if ($DryRun) {
        Write-Host "  [画面] $($text -replace "`n", ' / ')  → $dryAnswer" -ForegroundColor DarkGray
        return $dryAnswer
    }
    $owner = New-Object System.Windows.Forms.Form -Property @{ TopMost = $true; ShowInTaskbar = $false }
    try {
        return [string][System.Windows.Forms.MessageBox]::Show($owner, $text, $Title,
            [System.Windows.Forms.MessageBoxButtons]::$buttons,
            [System.Windows.Forms.MessageBoxIcon]::$icon)
    } finally { $owner.Dispose() }
}

# 止める時の画面。設定ファイルの中身（API キーを含む）は決して出さない。番号だけ出す
function Stop-WithError([string]$text, [string]$code) {
    Write-Host "× [$code] $text" -ForegroundColor Red
    # インストーラーが閉じた Handy は、設定が残っていれば開き直してから終わる
    if ($script:HandyStopped -and $script:HandyExe -and -not $DryRun -and (Test-Path -LiteralPath $SettingsFile)) {
        try { Start-Process -FilePath $script:HandyExe | Out-Null } catch { }
    }
    [void](Show-Msg ("うまくいきませんでした（番号: $code）`n`n" + $text + "`n`n分からない時は、この番号を配ってくれた人に伝えてください。") 'OK' 'Error')
    exit 1
}

# API キーを伏せ字で受け取る画面
function Read-ApiKey {
    $form = New-Object System.Windows.Forms.Form -Property @{
        Text = $Title; Width = 520; Height = 210; TopMost = $true
        FormBorderStyle = 'FixedDialog'; MaximizeBox = $false; MinimizeBox = $false; StartPosition = 'CenterScreen'
    }
    $label = New-Object System.Windows.Forms.Label -Property @{
        Text = "Anthropic の API キーを貼り付けてください（sk-ant- で始まる文字）。`n空のまま OK を押すと、AI 補正は設定しません。"
        Left = 16; Top = 14; Width = 480; Height = 44
    }
    $box = New-Object System.Windows.Forms.TextBox -Property @{ Left = 16; Top = 66; Width = 470; UseSystemPasswordChar = $true }
    $ok = New-Object System.Windows.Forms.Button -Property @{ Text = 'OK'; Left = 300; Top = 110; Width = 88; DialogResult = 'OK' }
    $cancel = New-Object System.Windows.Forms.Button -Property @{ Text = 'キャンセル'; Left = 398; Top = 110; Width = 88; DialogResult = 'Cancel' }
    $form.Controls.AddRange(@($label, $box, $ok, $cancel))
    $form.AcceptButton = $ok; $form.CancelButton = $cancel
    try {
        if ($form.ShowDialog() -eq 'OK') { return $box.Text }
        return ''
    } finally { $form.Dispose() }
}

# 電子署名が本物で、名義が Handy の公式のものか
function Test-HandySignature([string]$path) {
    $sig = Get-AuthenticodeSignature -LiteralPath $path
    if ($sig.Status -ne 'Valid' -or -not $sig.SignerCertificate) { return $false }
    $name = $sig.SignerCertificate.GetNameInfo([System.Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false)
    return ($name -eq $SignerName)
}

# 入っている Handy の本体（handy.exe）を探す。見つからなければ $null
function Find-HandyExe {
    $candidates = @(
        (Join-Path $env:LOCALAPPDATA 'Handy\handy.exe'),
        (Join-Path $env:ProgramFiles 'Handy\handy.exe')
    )
    $keys = @(
        'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    foreach ($k in $keys) {
        Get-ItemProperty $k -ErrorAction SilentlyContinue |
            Where-Object { $_.PSObject.Properties['DisplayName'] -and $_.DisplayName -eq 'Handy' -and
                           $_.PSObject.Properties['InstallLocation'] -and $_.InstallLocation } |
            ForEach-Object { $candidates += (Join-Path $_.InstallLocation.Trim('"') 'handy.exe') }
    }
    foreach ($c in $candidates) { if ($c -and (Test-Path -LiteralPath $c)) { return (Resolve-Path -LiteralPath $c).Path } }
    return $null
}

function Get-HandyVersion([string]$exe) {
    $raw = (Get-Item -LiteralPath $exe).VersionInfo.ProductVersion
    if ($raw -match '^(\d+\.\d+\.\d+)') { return [version]$Matches[1] }
    return [version]'0.0.0'
}

# 決めた版の公式インストーラーをダウンロードし、中身の一致と電子署名を確かめる
function Get-HandyInstaller {
    New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
    $exe = Join-Path $WorkDir $SetupName
    Write-Host "  Handy $HandyVersion をダウンロード中（約 17 MB）..."
    $tries = 0
    while ($true) {
        try { Invoke-WebRequest -Uri $SetupUrl -OutFile $exe -UseBasicParsing -TimeoutSec 180; break }
        catch {
            $tries++
            if ($tries -ge 3) { Stop-WithError 'Handy をダウンロードできませんでした。インターネットにつながっているか確かめて、もう一度 インストール.bat を開いてください。' 'E-DL' }
            Write-Host "  つながらなかったので、5 秒後にもう一度試します（$tries/3）" -ForegroundColor Yellow
            Start-Sleep -Seconds 5
        }
    }
    $hash = (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash
    if ($hash -ne $SetupSha256) { Stop-WithError 'ダウンロードしたファイルが、公式の Handy と一致しませんでした。安全のため中止します。' 'E-HASH' }
    if (-not (Test-HandySignature $exe)) { Stop-WithError 'ダウンロードした Handy の電子署名を確かめられませんでした。安全のため中止します。' 'E-SIGN' }
    Write-Host "  中身の一致と電子署名 OK（$SignerName）"
    return $exe
}

# 設定を読む。壊れていても中身は画面に出さない
function Read-Settings {
    if (-not (Test-Path -LiteralPath $SettingsFile)) { return $null }
    try {
        $text = [IO.File]::ReadAllText($SettingsFile, [Text.Encoding]::UTF8)
        $obj = $text | ConvertFrom-Json
    } catch {
        Stop-WithError 'Handy の設定ファイルを読めませんでした。Handy を一度開いて閉じてから、もう一度試してください。' 'E-READ'
    }
    if (-not $obj.PSObject.Properties['settings']) { Stop-WithError 'Handy の設定ファイルの形が想定と違いました。' 'E-SHAPE' }
    return $obj
}

function Test-OnboardingFlag($obj) {
    return [bool]($obj -and $obj.settings.PSObject.Properties['onboarding_completed'] -and $obj.settings.onboarding_completed -eq $true)
}
function Test-ModelSelected($obj) {
    return [bool]($obj -and $obj.settings.PSObject.Properties['selected_model'] -and [string]$obj.settings.selected_model)
}

# Handy の中の Anthropic の接続先が、1 件だけで、公式の場所か
function Test-AnthropicProvider($obj) {
    $list = @($obj.settings.post_process_providers | Where-Object { $_ -and $_.id -eq 'anthropic' })
    return ($list.Count -eq 1 -and ([string]$list[0].base_url).TrimEnd('/') -eq $AnthropicBase)
}

# オブジェクトに項目が無ければ足し、あれば上書きする
function Set-Prop($obj, [string]$name, $value) {
    if ($obj.PSObject.Properties[$name]) { $obj.$name = $value }
    else { $obj | Add-Member -NotePropertyName $name -NotePropertyValue $value }
}

# ショートカットの項目が無ければ Handy と同じ形で作り、キーを入れる
function Set-Binding($bindings, [string]$id, [string]$key, [string]$name, [string]$desc, [string]$defaultKey) {
    if ($bindings.PSObject.Properties[$id] -and $bindings.$id) {
        $b = $bindings.$id
        if (-not $b.PSObject.Properties['id']) { Set-Prop $b 'id' $id }
        if (-not $b.PSObject.Properties['name']) { Set-Prop $b 'name' $name }
        if (-not $b.PSObject.Properties['description']) { Set-Prop $b 'description' $desc }
        if (-not $b.PSObject.Properties['default_binding']) { Set-Prop $b 'default_binding' $defaultKey }
        Set-Prop $b 'current_binding' $key
        return
    }
    if ($bindings.PSObject.Properties[$id]) { $bindings.PSObject.Properties.Remove($id) }
    $bindings | Add-Member -NotePropertyName $id -NotePropertyValue ([pscustomobject]@{
        id = $id; name = $name; description = $desc; default_binding = $defaultKey; current_binding = $key })
}

# この画面（ログイン中の自分）で動いている Handy。場所が分からない物も含める（同じ設定ファイルを使うため）
function Get-HandyProcesses {
    $mySession = (Get-Process -Id $PID).SessionId
    return @(Get-Process -Name 'handy' -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -eq $mySession })
}

# 書き込みの前に Handy を閉じる。まず本人に終了してもらい、残っていれば本人の了解を得て閉じる
function Stop-Handy {
    if ((Get-HandyProcesses).Count -eq 0) { return }
    if ($DryRun) { Write-Host '  [試験] Handy は止めない'; return }
    while ((Get-HandyProcesses).Count -gt 0) {
        $ans = Show-Msg ("設定を書き込むため、Handy をいったん終了してください。`n`n" +
            "画面右下の Handy のアイコン（見えなければ「^」を押すと出ます）を右クリックして「終了」を押し、`nそのあと、この画面の「OK」を押してください。`n`n" +
            "「キャンセル」を押すと、インストーラーが Handy を閉じます（話している途中なら、その文字起こしは消えます）。") 'OKCancel' 'Information' 'OK'
        if ($ans -eq 'Cancel') {
            Get-HandyProcesses | Stop-Process -Force
            for ($i = 0; $i -lt 30 -and (Get-HandyProcesses).Count -gt 0; $i++) { Start-Sleep -Milliseconds 500 }
            if ((Get-HandyProcesses).Count -gt 0) { Stop-WithError 'Handy を閉じられませんでした。PC を再起動してから、もう一度 インストール.bat を開いてください。' 'E-STOP' }
        } else {
            for ($i = 0; $i -lt 10 -and (Get-HandyProcesses).Count -gt 0; $i++) { Start-Sleep -Milliseconds 500 }
        }
    }
    $script:HandyStopped = $true
}

function Start-Handy([string]$exe) {
    if ($DryRun) { Write-Host '  [試験] Handy は起動しない'; return }
    if ((Get-HandyProcesses).Count -gt 0) { return }
    Start-Process -FilePath $exe | Out-Null
}

# 一時ファイルに書いて読み直し、確かめてから入れ替える（途中で止まっても元の設定は残る）
function Save-Settings($obj, [string]$backupPath, [string]$stamp) {
    $json = ConvertTo-Json -InputObject $obj -Depth 30
    $tmp = "$SettingsFile.tmp-handyja-$stamp"
    try {
        [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding($false)))
        $check = [IO.File]::ReadAllText($tmp, [Text.Encoding]::UTF8) | ConvertFrom-Json
        if ($check.settings.selected_language -ne 'ja') { throw 'verify' }
    } catch {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
        Stop-WithError '設定を書き込めませんでした。元の設定はそのままです。' 'E-VERIFY'
    }
    try {
        [IO.File]::Replace($tmp, $SettingsFile, $backupPath)
    } catch {
        # 入れ替えに失敗した時: 元の名前が空いていたら控えから戻し、一時ファイル（キー入り）を消す
        if (-not (Test-Path -LiteralPath $SettingsFile) -and (Test-Path -LiteralPath $backupPath)) {
            Copy-Item -LiteralPath $backupPath -Destination $SettingsFile
        }
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
        Stop-WithError '設定を入れ替えられませんでした。元の設定に戻してあります。PC を再起動してから、もう一度試してください。' 'E-REPLACE'
    }
}

# ---------------------------------------------------------------- 本体

try {
    Write-Host "==== $Title のインストール ====" -ForegroundColor Green
    if ($DryRun) {
        $full = [IO.Path]::GetFullPath($DataDir).TrimEnd('\')
        if ($full -ieq [IO.Path]::GetFullPath($RealDataDir).TrimEnd('\')) {
            Write-Host '試験モードでは、本物の設定の場所は使えません。-DataDir に設定のコピーの場所を渡してください。' -ForegroundColor Red
            exit 2
        }
        Write-Host "（試験モード: 何も入れず、書き込みは $full にだけ行います）" -ForegroundColor Yellow
    }

    # 二重に起動されたら止める（同じ設定ファイルを 2 つで書き換えないように）
    $script:SetupMutex = New-Object System.Threading.Mutex($false, 'Local\handy-ja-setup')
    if (-not $script:SetupMutex.WaitOne(0)) {
        Stop-WithError 'インストーラーがもう 1 つ動いています。先に開いた方を最後まで進めるか、閉じてください。' 'E-TWICE'
    }

    $arch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
    if ($arch -ne 'AMD64') {
        Stop-WithError ("このインストーラーは、ふつうの 64 ビット版 Windows（Intel・AMD の PC）用です。この PC の種類: $arch`n" +
            'ARM の PC の人は、Handy の配布ページから ARM 用（arm64）を入れ、README の「手で設定する」で進めてください。') 'E-ARCH'
    }

    if ($DownloadOnly) {
        $exe = Get-HandyInstaller
        Write-Host "  ダウンロードと確認だけ終えました: $exe"
        exit 0
    }

    $ans = Show-Msg ("声で文字入力するアプリ「Handy」を入れて、日本語向けに設定します。`n`n" +
        "・インターネットから Handy（約 17 MB）と、声を文字にする AI（約 900 MB）をダウンロードします`n" +
        "・管理者のパスワードは要りません`n" +
        "・途中で 1 回、Handy の画面で音声モデルを選んでもらいます`n`n" +
        "始めますか？") 'OKCancel' 'Question' 'OK'
    if ($ans -ne 'OK') { Write-Host '中止しました。'; exit 0 }

    # 1. Handy を入れる（入っていれば、本物か・新しさが足りるかを確かめる）
    Write-Step '1/4 Handy を入れる'
    $handyExe = Find-HandyExe
    if ($handyExe) {
        if (-not (Test-HandySignature $handyExe)) {
            Stop-WithError "入っている Handy の電子署名を確かめられませんでした。安全のため、これには設定を書きません。`n場所: $handyExe" 'E-OLDSIGN'
        }
        $ver = Get-HandyVersion $handyExe
        if ($ver -lt $MinVersion -and $DryRun) {
            Write-Host "  [試験] 入っている Handy は古い版（$ver）。本番ならここで止まる" -ForegroundColor Yellow
        } elseif ($ver -lt $MinVersion) {
            Stop-WithError ("入っている Handy が古い版です（$ver）。`n画面右下の Handy のアイコンを右クリック →「アップデートを確認…」で新しくしてから、もう一度 インストール.bat を開いてください。") 'E-OLDVER'
        }
        Write-Host "  もう入っています: $handyExe（$ver）"
    } elseif ($DryRun) {
        Write-Host '  [試験] Handy は入っていないが、入れない'
    } else {
        $setup = Get-HandyInstaller
        Write-Host '  インストール中...'
        $proc = Start-Process -FilePath $setup -ArgumentList '/P' -PassThru -Wait
        if ($proc.ExitCode -ne 0) { Stop-WithError "Handy のインストールが途中で止まりました（終了コード $($proc.ExitCode)）。" 'E-INSTALL' }
        Start-Sleep -Seconds 2
        $handyExe = Find-HandyExe
        if (-not $handyExe) { Stop-WithError 'Handy を入れたはずですが、本体が見つかりませんでした。' 'E-NOTFOUND' }
        Write-Host "  入りました: $handyExe"
    }
    $script:HandyExe = $handyExe

    # 2. Handy の最初の案内（音声モデルの選択）を本人に済ませてもらう
    Write-Step '2/4 声を文字にする AI（音声モデル）を選ぶ'
    $s = Read-Settings
    if (-not ((Test-OnboardingFlag $s) -and (Test-ModelSelected $s))) {
        if ($DryRun) { Write-Host '  [試験] 最初の案内かモデル選びが済んでいない設定です。本番ならここで待つので、書き込まずに終わります'; exit 0 }
        Start-Handy $handyExe
        while ($true) {
            if (Test-OnboardingFlag $s) {
                # 案内は済んでいるのにモデルが無い人は、Handy の設定画面で選ぶ
                $msg = "Handy の設定画面の「モデル」で「Fun-ASR Nano Multilingual」を選んでダウンロードしてください。`n" +
                       "（Handy の画面が出ていなければ、画面右下の Handy のアイコンをクリックすると開きます）`n`n" +
                       "ダウンロードが終わったら、この画面の「OK」を押してください。"
                $notYet = "まだ音声モデルが選ばれていないようです。`nダウンロードが終わってから、もう一度「OK」を押してください。"
            } else {
                $msg = "Handy の画面が開きます。次のとおり進めてください。`n`n" +
                       "① 言語を聞かれたら「日本語」を選ぶ`n" +
                       "② 音声モデルの一覧から「Fun-ASR Nano Multilingual」を選んでダウンロードする`n" +
                       "    （見当たらなければ「全 ○ 個のモデルを表示」を押して探す）`n" +
                       "③ そのまま案内を進め、「準備完了です」の画面で「完了」を押す`n`n" +
                       "Handy の「完了」を押し終えたら、この画面の「OK」を押してください。"
                $notYet = "まだ Handy の最初の案内が終わっていないようです。`nHandy の画面で最後の「完了」まで押してから、もう一度「OK」を押してください。"
            }
            $ans = Show-Msg $msg 'OKCancel' 'Information' 'OK'
            if ($ans -ne 'OK') { Write-Host '中止しました。Handy はそのまま使えます。'; exit 0 }
            $s = Read-Settings
            if ((Test-OnboardingFlag $s) -and (Test-ModelSelected $s)) { break }
            [void](Show-Msg $notYet 'OK' 'Warning')
        }
    } else {
        Write-Host "  最初の案内は済んでいます（音声モデル: $($s.settings.selected_model)）"
    }
    if (-not $s) { Stop-WithError 'Handy の設定ファイルが見つかりませんでした。Handy を一度開いてから、もう一度試してください。' 'E-NOSETTINGS' }
    if (-not ([string]$s.settings.selected_model).StartsWith('handy-computer/Fun-ASR-MLT-Nano-2512-gguf/')) {
        Write-Host "  （選ばれている音声モデル: $($s.settings.selected_model)。日本語なら Fun-ASR Nano Multilingual がおすすめです）" -ForegroundColor Yellow
    }

    # 3. AI 補正を使うか聞く
    Write-Step '3/4 AI 補正（任意）'
    $key = ''
    $aiBefore = [bool]($s.settings.post_process_enabled -eq $true -and $s.settings.post_process_api_keys -and
                       $s.settings.post_process_api_keys.PSObject.Properties[[string]$s.settings.post_process_provider_id] -and
                       [string]$s.settings.post_process_api_keys.([string]$s.settings.post_process_provider_id))
    $dryAi = if ($ApiKey) { 'Yes' } else { 'No' }
    $head = "AI 補正も使いますか？`n`n"
    if ($aiBefore) { $head = "AI 補正は、もう設定されています（右 Shift で使えます）。`n今回、Anthropic の API キーを入れ直しますか？`n`n" }
    $ans = Show-Msg ($head +
        "右 Shift を押しながら話すと、AI が誤変換・句読点を直してから入力します。`n" +
        "・Anthropic の API キー（有料・使った分だけ）が必要です`n" +
        "・使うたびに、文字起こしした文と補正の指示文が Anthropic に送られます（声は送りません）`n" +
        "・あとからでも設定できます`n`n" +
        "API キーを持っていて、今入れる時だけ「はい」を押してください。") 'YesNo' 'Question' $dryAi
    if ($ans -eq 'Yes') {
        if (-not (Test-AnthropicProvider $s)) {
            [void](Show-Msg ("Handy の中の Anthropic の接続先が、公式（$AnthropicBase）と違うため、API キーは入れません。") 'OK' 'Warning')
        } else {
            while ($true) {
                $key = if ($DryRun) { $ApiKey } else { Read-ApiKey }
                $key = ([string]$key).Trim()
                if (-not $key -or ($key -match '^sk-ant-[A-Za-z0-9_\-]{20,}$')) { break }
                $retry = Show-Msg "API キーの形が違うようです（sk-ant- で始まる長い文字です）。`nもう一度貼り付けますか？" 'YesNo' 'Warning' 'No'
                if ($retry -ne 'Yes') { $key = ''; break }
            }
        }
    }

    # 4. 日本語向けの設定を書き込む（Handy を閉じてから書き、終わったら起動し直す）
    Write-Step '4/4 日本語向けの設定を書き込む'
    Stop-Handy
    $s = Read-Settings
    $st = $s.settings
    if ($key -and -not (Test-AnthropicProvider $s)) {
        [void](Show-Msg ("Handy の中の Anthropic の接続先が、公式（$AnthropicBase）と違うため、API キーは入れません。") 'OK' 'Warning')
        $key = ''
    }
    if (-not $st.PSObject.Properties['bindings'] -or -not $st.bindings) { Set-Prop $st 'bindings' ([pscustomobject]@{}) }

    Set-Prop $st 'selected_language' 'ja'
    Set-Prop $st 'app_language' 'ja'
    Set-Prop $st 'shortcut_activation' 'push_to_talk'
    Set-Binding $st.bindings 'transcribe' 'ctrl_right' 'Transcribe' 'Converts your speech into text.' 'ctrl+space'

    $promptKept = $false
    if ($key) {
        Set-Prop $st 'experimental_enabled' $true
        Set-Prop $st 'post_process_enabled' $true
        Set-Prop $st 'post_process_provider_id' 'anthropic'
        if (-not $st.PSObject.Properties['post_process_api_keys'] -or -not $st.post_process_api_keys) { Set-Prop $st 'post_process_api_keys' ([pscustomobject]@{}) }
        if (-not $st.PSObject.Properties['post_process_models'] -or -not $st.post_process_models) { Set-Prop $st 'post_process_models' ([pscustomobject]@{}) }
        Set-Prop $st.post_process_api_keys 'anthropic' $key
        Set-Prop $st.post_process_models 'anthropic' $AiModel
        $prompts = @($st.post_process_prompts | Where-Object { $_ })
        if (@($prompts | Where-Object { $_.id -eq $PromptId }).Count -gt 0) {
            $promptKept = $true     # 自分で直した用語集を、配布時の内容で上書きしない
        } else {
            $promptText = [IO.File]::ReadAllText($PromptFile, [Text.Encoding]::UTF8).TrimEnd()
            $prompts += [pscustomobject]@{ id = $PromptId; name = $PromptName; prompt = $promptText }
        }
        Set-Prop $st 'post_process_prompts' $prompts
        Set-Prop $st 'post_process_selected_prompt_id' $PromptId
        Set-Binding $st.bindings 'transcribe_with_post_process' 'shift_right' 'Transcribe with Post-Processing' 'Converts your speech into text and applies AI post-processing.' 'ctrl+shift+space'
    }

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $backup = "$SettingsFile.bak-handyja-$stamp"
    Save-Settings $s $backup $stamp
    Write-Host "  元の設定の控え: $(Split-Path -Leaf $backup)（API キーが入っていることがあるので、人に送らない）"

    # 書けた内容を読み直して、実際に入った物だけを報告する
    $after = (Read-Settings).settings
    $okLang = $after.selected_language -eq 'ja'
    $okKey  = $after.bindings.transcribe.current_binding -eq 'ctrl_right'
    $okAi   = [bool]($key -and $after.post_process_enabled -eq $true -and $after.bindings.transcribe_with_post_process.current_binding -eq 'shift_right')
    $aiText = if ($okAi) { '今回キーを保存' } elseif ($aiBefore) { '前からの設定のまま有効' } else { '使わない' }
    Write-Host "  言語=日本語: $okLang ／ 右 Ctrl で録音: $okKey ／ AI 補正: $aiText"
    if ($promptKept) { Write-Host '  （AI 補正の指示文は、前からあった物をそのまま使います）' }
    if (-not ($okLang -and $okKey)) { Stop-WithError '設定を書いたはずですが、読み直すと入っていませんでした。' 'E-AFTER' }

    Start-Handy $handyExe
    $script:HandyStopped = $false

    $done = "できました。`n`n" +
        "メモ帳などを開いて、右 Ctrl を押しながら「テストです」と話し、離してください。文字が入れば成功です。`n"
    if ($okAi) { $done += "`nAI 補正の API キーを保存しました。右 Shift を押しながら話して、直った文字が入るか 1 回試してください。`n" }
    elseif ($aiBefore) { $done += "`nAI 補正は前からの設定のまま、右 Shift で使えます。`n" }
    $done += "`nHandy は画面右下（タスクトレイ）に常駐します。`nPC の起動と同時に立ち上げたい時は、Handy の設定「詳細設定」で「起動時に実行」をオンにしてください。"
    [void](Show-Msg $done 'OK' 'Information')
    Write-Host ''
    Write-Host '完了しました。この画面は閉じてかまいません。' -ForegroundColor Green
}
catch {
    # 予期しない失敗。中身（設定や API キー）を含みうる文面は出さず、種類と行番号だけを出す
    $line = if ($_.InvocationInfo) { $_.InvocationInfo.ScriptLineNumber } else { 0 }
    Stop-WithError "予期しない問題で止まりました（$($_.Exception.GetType().Name)）。" "E-$line"
}
