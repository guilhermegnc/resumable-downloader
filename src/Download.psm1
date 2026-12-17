#Requires -Version 5.1

Set-StrictMode -Version 2.0

Add-Type -AssemblyName System.Net.Http

function Get-BaixarUrlHash {
    param([Parameter(Mandatory = $true)][string]$Url)

    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Url)
        $hash = $sha.ComputeHash($bytes)
        return ([System.BitConverter]::ToString($hash)).Replace('-', '').ToLowerInvariant()
    }
    finally {
        $sha.Dispose()
    }
}

function Test-BaixarFileName {
    param([AllowNull()][string]$Name)

    if ([string]::IsNullOrWhiteSpace($Name) -or $Name.Length -gt 180) {
        return $false
    }
    if ($Name -ne $Name.Trim() -or $Name -eq '.' -or $Name -eq '..') {
        return $false
    }
    if ($Name -match '[\x00-\x1F\x7F]' -or $Name.IndexOfAny([System.IO.Path]::GetInvalidFileNameChars()) -ge 0) {
        return $false
    }
    if ([System.IO.Path]::IsPathRooted($Name) -or $Name.Contains('/') -or $Name.Contains('\')) {
        return $false
    }
    if ($Name.EndsWith('.') -or $Name.EndsWith(' ')) {
        return $false
    }
    if ($Name -match '^(?i)(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)') {
        return $false
    }

    return $true
}

function ConvertTo-BaixarSafeFileName {
    param([AllowNull()][string]$Name)

    if ([string]::IsNullOrWhiteSpace($Name)) {
        return $null
    }

    $candidate = $Name.Trim().Trim('"').Replace('\', '/')
    $candidate = ($candidate -split '/')[-1]
    $candidate = [System.Text.RegularExpressions.Regex]::Replace(
        $candidate,
        '[<>:"/\\|?*\x00-\x1F\x7F]',
        '_'
    ).Trim().TrimEnd([char[]]@('.', ' '))

    if ($candidate -match '^(?i)(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)') {
        $candidate = "_$candidate"
    }

    if ($candidate.Length -gt 180) {
        $extension = [System.IO.Path]::GetExtension($candidate)
        $stem = [System.IO.Path]::GetFileNameWithoutExtension($candidate)
        $stemLength = [Math]::Min($stem.Length, 180 - $extension.Length)
        if ($stemLength -gt 0) {
            $candidate = $stem.Substring(0, $stemLength).TrimEnd([char[]]@('.', ' ')) + $extension
        }
    }

    if (Test-BaixarFileName -Name $candidate) {
        return $candidate
    }

    return $null
}

function Get-BaixarNameFromUrl {
    param([Parameter(Mandatory = $true)][System.Uri]$Uri)

    $path = $Uri.AbsolutePath.TrimEnd('/')
    if ([string]::IsNullOrWhiteSpace($path)) {
        return $null
    }

    $segment = ($path -split '/')[-1]
    try {
        $segment = [System.Uri]::UnescapeDataString($segment)
    }
    catch {
        return $null
    }

    if ($segment -match '^[A-Za-z0-9_-]+={0,2}$' -and $segment.Length -ge 8) {
        try {
            $base64 = $segment.Replace('-', '+').Replace('_', '/')
            $padding = (4 - ($base64.Length % 4)) % 4
            $base64 = $base64.PadRight($base64.Length + $padding, '=')
            $decoded = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($base64))
            if ((Test-BaixarFileName -Name $decoded) -and -not [string]::IsNullOrEmpty([System.IO.Path]::GetExtension($decoded))) {
                return $decoded
            }
        }
        catch {
            Write-Verbose 'O segmento final da URL não contém um nome Base64 válido.'
        }
    }

    return ConvertTo-BaixarSafeFileName -Name $segment
}

function Format-BaixarSize {
    param([Parameter(Mandatory = $true)][double]$Bytes)

    $units = @('B', 'KB', 'MB', 'GB', 'TB')
    $value = [Math]::Max(0, $Bytes)
    $unit = 0
    while ($value -ge 1024 -and $unit -lt ($units.Count - 1)) {
        $value /= 1024
        $unit++
    }

    if ($unit -eq 0) {
        return ('{0:N0} {1}' -f $value, $units[$unit])
    }
    return ('{0:N1} {1}' -f $value, $units[$unit])
}

function Get-BaixarRetryDelay {
    param(
        [Parameter(Mandatory = $true)][int]$Attempt,
        [Parameter(Mandatory = $true)][int]$BaseDelay,
        [AllowNull()][Nullable[double]]$RetryAfter
    )

    if ($BaseDelay -eq 0 -and $null -eq $RetryAfter) {
        return 0
    }

    $exponential = [Math]::Min(30, $BaseDelay * [Math]::Pow(2, $Attempt - 1))
    $jitter = if ($BaseDelay -gt 0) { Get-Random -Minimum 0 -Maximum ($BaseDelay + 1) } else { 0 }
    $delay = $exponential + $jitter
    if ($null -ne $RetryAfter) {
        $delay = [Math]::Max($delay, [Math]::Ceiling([double]$RetryAfter))
    }

    return [int][Math]::Min(300, $delay)
}

function Read-BaixarMetadata {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not [System.IO.File]::Exists($Path)) {
        return $null
    }

    try {
        $metadata = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
        if ([string]::IsNullOrWhiteSpace($metadata.UrlHash)) {
            return $null
        }
        return $metadata
    }
    catch {
        Write-Verbose 'Os metadados da retomada são inválidos; o download será reiniciado.'
        return $null
    }
}

function Write-BaixarMetadata {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][hashtable]$Metadata
    )

    $temporaryPath = "$Path.tmp"
    $json = $Metadata | ConvertTo-Json -Depth 3
    [System.IO.File]::WriteAllText($temporaryPath, $json, [System.Text.UTF8Encoding]::new($false))
    if ([System.IO.File]::Exists($Path)) {
        $backupPath = "$Path.$([Guid]::NewGuid().ToString('N')).bak"
        try {
            [System.IO.File]::Replace($temporaryPath, $Path, $backupPath)
        }
        finally {
            if ([System.IO.File]::Exists($backupPath)) {
                [System.IO.File]::Delete($backupPath)
            }
        }
    }
    else {
        [System.IO.File]::Move($temporaryPath, $Path)
    }
}

function Get-BaixarHttpClient {
    $handler = [System.Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $true
    $client = [System.Net.Http.HttpClient]::new($handler)
    $client.Timeout = [System.Threading.Timeout]::InfiniteTimeSpan
    $client.DefaultRequestHeaders.UserAgent.ParseAdd('Baixar/2.0')
    return $client
}

function Get-BaixarRemoteFileName {
    param(
        [Parameter(Mandatory = $true)][System.Net.Http.HttpClient]$Client,
        [Parameter(Mandatory = $true)][System.Uri]$Uri,
        [Parameter(Mandatory = $true)][int]$Timeout
    )

    $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Head, $Uri)
    $response = $null
    $cancellation = [System.Threading.CancellationTokenSource]::new()
    try {
        $request.Headers.AcceptEncoding.ParseAdd('identity')
        $cancellation.CancelAfter([TimeSpan]::FromSeconds($Timeout))
        $response = $Client.SendAsync($request, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead, $cancellation.Token).GetAwaiter().GetResult()
        if (-not $response.IsSuccessStatusCode) {
            return $null
        }

        $disposition = $response.Content.Headers.ContentDisposition
        if ($null -eq $disposition) {
            return $null
        }

        $name = $disposition.FileNameStar
        if ([string]::IsNullOrWhiteSpace($name)) {
            $name = $disposition.FileName
        }
        return ConvertTo-BaixarSafeFileName -Name $name
    }
    catch {
        Write-Verbose "Não foi possível descobrir o nome pelo cabeçalho: $($_.Exception.Message)"
        return $null
    }
    finally {
        if ($null -ne $response) {
            $response.Dispose()
        }
        $request.Dispose()
        $cancellation.Dispose()
    }
}

function Copy-BaixarContent {
    param(
        [Parameter(Mandatory = $true)][System.Net.Http.HttpResponseMessage]$Response,
        [Parameter(Mandatory = $true)][System.IO.FileStream]$FileStream,
        [Parameter(Mandatory = $true)][long]$Offset,
        [Parameter(Mandatory = $true)][string]$DisplayName,
        [AllowNull()][Nullable[long]]$ExpectedTotal,
        [Parameter(Mandatory = $true)][int]$Timeout,
        [Parameter(Mandatory = $true)][double]$MinimumBytesPerSecond,
        [Parameter(Mandatory = $true)][int]$SpeedWindow
    )

    if ($Response.StatusCode -eq [System.Net.HttpStatusCode]::OK) {
        $FileStream.SetLength(0)
        $FileStream.Position = 0
        $Offset = 0
    }
    else {
        $FileStream.SetLength($Offset)
        $FileStream.Position = $Offset
    }

    $contentStream = $Response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
    $buffer = New-Object byte[] 65536
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $speedWatchStart = 0.0
    $speedStartPosition = $Offset
    $lastProgressUpdate = -1.0
    try {
        while ($true) {
            $readCancellation = [System.Threading.CancellationTokenSource]::new()
            try {
                try {
                    $readTask = $contentStream.ReadAsync($buffer, 0, $buffer.Length, $readCancellation.Token)
                    $timeoutTask = [System.Threading.Tasks.Task]::Delay([TimeSpan]::FromSeconds($Timeout), $readCancellation.Token)
                    $finishedTask = [System.Threading.Tasks.Task]::WhenAny($readTask, $timeoutTask).GetAwaiter().GetResult()
                    if ([Object]::ReferenceEquals($finishedTask, $timeoutTask)) {
                        throw [System.TimeoutException]::new("O servidor parou de responder por mais de $Timeout segundos.")
                    }
                    $read = $readTask.GetAwaiter().GetResult()
                }
                catch [System.OperationCanceledException] {
                    throw [System.TimeoutException]::new("O servidor parou de responder por mais de $Timeout segundos.", $_.Exception)
                }
                catch [System.IO.IOException] {
                    throw [System.Net.Http.HttpRequestException]::new('A conexão foi interrompida durante a leitura.', $_.Exception)
                }
            }
            finally {
                $readCancellation.Cancel()
                $readCancellation.Dispose()
            }

            if ($read -eq 0) {
                break
            }

            $FileStream.Write($buffer, 0, $read)
            $elapsed = $watch.Elapsed.TotalSeconds
            $windowElapsed = $elapsed - $speedWatchStart
            if ($MinimumBytesPerSecond -gt 0 -and $windowElapsed -ge $SpeedWindow) {
                $windowBytes = $FileStream.Position - $speedStartPosition
                $windowSpeed = $windowBytes / $windowElapsed
                if ($windowSpeed -lt $MinimumBytesPerSecond) {
                    throw [System.TimeoutException]::new("A velocidade ficou abaixo do mínimo configurado ($([Math]::Round($windowSpeed)) B/s).")
                }
                $speedWatchStart = $elapsed
                $speedStartPosition = $FileStream.Position
            }

            if ($elapsed - $lastProgressUpdate -ge 0.5) {
                $speed = ($FileStream.Position - $Offset) / [Math]::Max($elapsed, 0.001)
                $status = '{0}/s • {1} recebidos' -f (Format-BaixarSize -Bytes $speed), (Format-BaixarSize -Bytes $FileStream.Position)
                $percent = -1
                if ($null -ne $ExpectedTotal -and $ExpectedTotal -gt 0) {
                    $percent = [Math]::Min(100, [int](($FileStream.Position * 100) / $ExpectedTotal))
                    if ($speed -gt 0) {
                        $remaining = [TimeSpan]::FromSeconds([Math]::Max(0, ($ExpectedTotal - $FileStream.Position) / $speed))
                        $status += ' • restante {0:hh\:mm\:ss}' -f $remaining
                    }
                }

                if ($percent -ge 0) {
                    Write-Progress -Activity "Baixando $DisplayName" -Status $status -PercentComplete $percent
                }
                else {
                    Write-Progress -Activity "Baixando $DisplayName" -Status $status
                }
                $lastProgressUpdate = $elapsed
            }
        }

        $FileStream.Flush()
        if ($null -ne $ExpectedTotal -and $FileStream.Length -ne $ExpectedTotal) {
            throw [System.Net.Http.HttpRequestException]::new("O servidor encerrou o conteúdo com tamanho inesperado (esperado: $ExpectedTotal; atual: $($FileStream.Length)).")
        }
    }
    finally {
        $watch.Stop()
        $contentStream.Dispose()
        Write-Progress -Activity "Baixando $DisplayName" -Completed
    }
}

function Complete-BaixarFile {
    param(
        [Parameter(Mandatory = $true)][string]$PartPath,
        [Parameter(Mandatory = $true)][string]$MetadataPath,
        [Parameter(Mandatory = $true)][string]$FinalPath,
        [AllowNull()][string]$ExpectedSha256,
        [Parameter(Mandatory = $true)][bool]$Force
    )

    $actualHash = (Get-FileHash -LiteralPath $PartPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if (-not [string]::IsNullOrWhiteSpace($ExpectedSha256) -and $actualHash -ne $ExpectedSha256.ToLowerInvariant()) {
        throw [System.IO.InvalidDataException]::new("SHA-256 divergente. Esperado: $($ExpectedSha256.ToLowerInvariant()); calculado: $actualHash. O arquivo .part foi preservado.")
    }

    if ([System.IO.File]::Exists($FinalPath)) {
        if (-not $Force) {
            throw [System.IO.IOException]::new("O destino '$FinalPath' apareceu durante o download. Use -Forcar para substituí-lo.")
        }
        $backupPath = "$FinalPath.$([Guid]::NewGuid().ToString('N')).bak"
        try {
            [System.IO.File]::Replace($PartPath, $FinalPath, $backupPath)
        }
        finally {
            if ([System.IO.File]::Exists($backupPath)) {
                [System.IO.File]::Delete($backupPath)
            }
        }
    }
    else {
        [System.IO.File]::Move($PartPath, $FinalPath)
    }

    if ([System.IO.File]::Exists($MetadataPath)) {
        [System.IO.File]::Delete($MetadataPath)
    }

    return $actualHash
}

<#
.SYNOPSIS
    Baixa um arquivo HTTP/HTTPS para um destino local.

.DESCRIPTION
    Usa streaming, arquivo .part, retries limitados e retomada validada.
    O arquivo final só é criado após a conclusão e a validação de integridade.

.OUTPUTS
    PSCustomObject com Path, Length, Sha256, Elapsed e Attempts.
#>
function Invoke-Baixar {
    [CmdletBinding()]
    param(
        [Parameter(Position = 0)][string]$Url,
        [Parameter(Position = 1)][string]$Nome,
        [Parameter(Position = 2)][string]$Destino,
        [ValidateRange(1, 100)][int]$Tentativas = 5,
        [ValidateRange(1, 3600)][int]$Timeout = 30,
        [ValidateRange(0, 60)][int]$AtrasoRetry = 1,
        [ValidateRange(0, 104857600)][double]$VelocidadeMinimaMBs = 0,
        [ValidateRange(1, 3600)][int]$JanelaVelocidade = 90,
        [ValidatePattern('^[A-Fa-f0-9]{64}$')][string]$Sha256,
        [switch]$SemRetomada,
        [switch]$Forcar,
        [switch]$NaoInterativo
    )

    if ([string]::IsNullOrWhiteSpace($Url) -and -not $NaoInterativo) {
        $Url = Read-Host 'Cole a URL'
    }
    if ([string]::IsNullOrWhiteSpace($Url)) {
        throw [System.ArgumentException]::new('Informe a URL ou execute sem -NaoInterativo para digitá-la.')
    }

    $Uri = $null
    if (-not [System.Uri]::TryCreate($Url, [System.UriKind]::Absolute, [ref]$Uri) -or $Uri.Scheme -notin @('http', 'https')) {
        throw [System.ArgumentException]::new('A URL deve ser absoluta e usar HTTP ou HTTPS.')
    }
    $Url = $Uri.AbsoluteUri

    if ([string]::IsNullOrWhiteSpace($Destino)) {
        $Destino = Join-Path ([Environment]::GetFolderPath('UserProfile')) 'Downloads'
    }
    $destinationPath = [System.IO.Path]::GetFullPath($Destino)
    $null = [System.IO.Directory]::CreateDirectory($destinationPath)

    $client = Get-BaixarHttpClient
    $partStream = $null
    try {
        $safeName = $null
        if (-not [string]::IsNullOrWhiteSpace($Nome)) {
            if (-not (Test-BaixarFileName -Name $Nome)) {
                throw [System.ArgumentException]::new('O nome deve ser apenas um nome de arquivo válido no Windows, sem pastas ou caracteres reservados.')
            }
            $safeName = $Nome
        }
        else {
            $safeName = Get-BaixarNameFromUrl -Uri $Uri
            if ([string]::IsNullOrWhiteSpace($safeName)) {
                $safeName = Get-BaixarRemoteFileName -Client $client -Uri $Uri -Timeout $Timeout
            }
            if ([string]::IsNullOrWhiteSpace($safeName) -and -not $NaoInterativo) {
                $typedName = Read-Host 'Nome do arquivo (ex: arquivo.zip)'
                if (-not (Test-BaixarFileName -Name $typedName)) {
                    throw [System.ArgumentException]::new('O nome informado não é válido.')
                }
                $safeName = $typedName
            }
            if ([string]::IsNullOrWhiteSpace($safeName)) {
                $safeName = 'download.bin'
            }
        }

        $finalPath = [System.IO.Path]::GetFullPath((Join-Path $destinationPath $safeName))
        $finalDirectory = [System.IO.Path]::GetDirectoryName($finalPath).TrimEnd([char[]]@('\', '/'))
        $normalizedDestination = $destinationPath.TrimEnd([char[]]@('\', '/'))
        if (-not [string]::Equals($finalDirectory, $normalizedDestination, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw [System.ArgumentException]::new('O caminho de saída é inválido.')
        }
        if ([System.IO.File]::Exists($finalPath) -and -not $Forcar) {
            throw [System.IO.IOException]::new("O arquivo '$finalPath' já existe. Escolha outro nome ou use -Forcar.")
        }

        $partPath = "$finalPath.part"
        $metadataPath = "$finalPath.part.json"
        $urlHash = Get-BaixarUrlHash -Url $Url
        $totalWatch = [System.Diagnostics.Stopwatch]::StartNew()
        $partStream = [System.IO.FileStream]::new($partPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::Read)

        $metadata = Read-BaixarMetadata -Path $metadataPath
        if ($null -ne $metadata -and $metadata.UrlHash -ne $urlHash) {
            Write-Verbose 'A URL mudou desde a última tentativa; o arquivo parcial será reiniciado.'
            $metadata = $null
        }

        Write-Host "Arquivo: $finalPath" -ForegroundColor Cyan
        Write-Host "Destino parcial: $partPath" -ForegroundColor DarkGray

        $attempt = 1
        $forceRestart = $SemRetomada.IsPresent
        $expectedTotal = $null
        $completed = $false
        while ($attempt -le $Tentativas -and -not $completed) {
            $request = $null
            $response = $null
            $cancellation = $null
            try {
                $offset = 0
                if (-not $forceRestart -and $null -ne $metadata -and $partStream.Length -gt 0) {
                    $offset = $partStream.Length
                }

                $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, $Uri)
                $request.Headers.AcceptEncoding.ParseAdd('identity')
                if ($offset -gt 0) {
                    $request.Headers.Range = [System.Net.Http.Headers.RangeHeaderValue]::new($offset, $null)
                    if (-not [string]::IsNullOrWhiteSpace($metadata.ETag)) {
                        $request.Headers.IfRange = [System.Net.Http.Headers.RangeConditionHeaderValue]::new($metadata.ETag)
                    }
                    elseif (-not [string]::IsNullOrWhiteSpace($metadata.LastModified)) {
                        $lastModified = [DateTimeOffset]::MinValue
                        if ([DateTimeOffset]::TryParse($metadata.LastModified, [ref]$lastModified)) {
                            $request.Headers.IfRange = [System.Net.Http.Headers.RangeConditionHeaderValue]::new($lastModified)
                        }
                    }
                    Write-Verbose "Retomando a partir de $offset bytes."
                }

                Write-Host "Conectando (tentativa $attempt de $Tentativas)..." -ForegroundColor DarkCyan
                $cancellation = [System.Threading.CancellationTokenSource]::new()
                $cancellation.CancelAfter([TimeSpan]::FromSeconds($Timeout))
                try {
                    $response = $client.SendAsync($request, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead, $cancellation.Token).GetAwaiter().GetResult()
                }
                catch [System.OperationCanceledException] {
                    throw [System.TimeoutException]::new("O servidor não respondeu em $Timeout segundos.", $_.Exception)
                }
                $cancellation.CancelAfter([System.Threading.Timeout]::InfiniteTimeSpan)

                $statusCode = [int]$response.StatusCode
                if ($statusCode -eq 416 -and $offset -gt 0) {
                    $contentRange = $response.Content.Headers.ContentRange
                    if ($null -ne $contentRange -and $null -ne $contentRange.Length -and [long]$contentRange.Length -eq $offset) {
                        $expectedTotal = $offset
                        $completed = $true
                        Write-Verbose 'O arquivo parcial já contém todos os bytes remotos.'
                        continue
                    }
                    throw [System.IO.InvalidDataException]::new('O arquivo parcial é incompatível com o conteúdo remoto (HTTP 416).')
                }

                if ($statusCode -eq 416 -and $offset -eq 0) {
                    throw [System.InvalidOperationException]::new('O servidor recusou o intervalo solicitado (HTTP 416).')
                }

                if ($statusCode -notin @(200, 206)) {
                    $retryAfterValue = $null
                    $retryAfter = $response.Headers.RetryAfter
                    if ($null -ne $retryAfter) {
                        if ($null -ne $retryAfter.Delta) {
                            $retryAfterValue = [Math]::Max(0, $retryAfter.Delta.TotalSeconds)
                        }
                        elseif ($null -ne $retryAfter.Date) {
                            $retryAfterValue = [Math]::Max(0, ($retryAfter.Date - [DateTimeOffset]::UtcNow).TotalSeconds)
                        }
                    }

                    $message = "O servidor respondeu HTTP $statusCode ($($response.ReasonPhrase))."
                    if ($statusCode -in @(401, 403)) {
                        $message += ' O link pode exigir autenticação ou ter expirado.'
                    }
                    elseif ($statusCode -in @(404, 410)) {
                        $message += ' O arquivo não está mais disponível neste endereço.'
                    }

                    $isTransient = $statusCode -eq 408 -or $statusCode -eq 429 -or $statusCode -ge 500
                    if ($isTransient -and $attempt -lt $Tentativas) {
                        $delay = Get-BaixarRetryDelay -Attempt $attempt -BaseDelay $AtrasoRetry -RetryAfter $retryAfterValue
                        Write-Warning "$message Nova tentativa em $delay s."
                        if ($delay -gt 0) {
                            Start-Sleep -Seconds $delay
                        }
                        $attempt++
                        continue
                    }
                    throw [System.InvalidOperationException]::new($message)
                }

                $resumeAccepted = $statusCode -eq 206
                if ($offset -gt 0 -and $resumeAccepted) {
                    $contentRange = $response.Content.Headers.ContentRange
                    if ($null -eq $contentRange -or $null -eq $contentRange.From -or [long]$contentRange.From -ne $offset) {
                        throw [System.IO.InvalidDataException]::new('O servidor retornou um intervalo inválido para a retomada.')
                    }
                }
                elseif ($offset -eq 0 -and $resumeAccepted) {
                    $contentRange = $response.Content.Headers.ContentRange
                    if ($null -eq $contentRange -or $null -eq $contentRange.From -or [long]$contentRange.From -ne 0) {
                        throw [System.IO.InvalidDataException]::new('O servidor retornou um Content-Range inválido.')
                    }
                }

                if ($offset -gt 0 -and -not $resumeAccepted) {
                    Write-Verbose 'O servidor reiniciou o conteúdo ou o arquivo remoto mudou; o parcial será sobrescrito.'
                    $offset = 0
                }

                if ($resumeAccepted) {
                    $expectedTotal = $response.Content.Headers.ContentRange.Length
                }
                else {
                    $expectedTotal = $response.Content.Headers.ContentLength
                }

                $newMetadata = @{
                    UrlHash     = $urlHash
                    ETag        = if ($null -ne $response.Headers.ETag) { $response.Headers.ETag.ToString() } else { $null }
                    LastModified = if ($null -ne $response.Content.Headers.LastModified) { $response.Content.Headers.LastModified.ToString('o') } else { $null }
                    TotalLength = if ($null -ne $expectedTotal) { [long]$expectedTotal } else { $null }
                    UpdatedAt   = [DateTimeOffset]::UtcNow.ToString('o')
                }
                Write-BaixarMetadata -Path $metadataPath -Metadata $newMetadata
                $metadata = Read-BaixarMetadata -Path $metadataPath
                $forceRestart = $false

                Copy-BaixarContent -Response $response -FileStream $partStream -Offset $offset -DisplayName $safeName -ExpectedTotal $expectedTotal -Timeout $Timeout -MinimumBytesPerSecond ($VelocidadeMinimaMBs * 1MB) -SpeedWindow $JanelaVelocidade
                $completed = $true
            }
            catch [System.IO.InvalidDataException] {
                if ($attempt -ge $Tentativas -or $_.Exception.Message -like 'SHA-256*') {
                    throw
                }
                Write-Warning "$($_.Exception.Message) O download será reiniciado."
                $forceRestart = $true
                $metadata = $null
                $attempt++
            }
            catch [System.Net.Http.HttpRequestException] {
                if ($attempt -ge $Tentativas) {
                    throw
                }
                $delay = Get-BaixarRetryDelay -Attempt $attempt -BaseDelay $AtrasoRetry
                Write-Warning "$($_.Exception.Message) Nova tentativa em $delay s."
                if ($delay -gt 0) {
                    Start-Sleep -Seconds $delay
                }
                $attempt++
            }
            catch [System.TimeoutException] {
                if ($attempt -ge $Tentativas) {
                    throw
                }
                $delay = Get-BaixarRetryDelay -Attempt $attempt -BaseDelay $AtrasoRetry
                Write-Warning "$($_.Exception.Message) Nova tentativa em $delay s."
                if ($delay -gt 0) {
                    Start-Sleep -Seconds $delay
                }
                $attempt++
            }
            finally {
                if ($null -ne $response) {
                    $response.Dispose()
                }
                if ($null -ne $request) {
                    $request.Dispose()
                }
                if ($null -ne $cancellation) {
                    $cancellation.Dispose()
                }
                if ($null -ne $partStream -and $partStream.CanWrite) {
                    $partStream.Flush()
                }
            }
        }

        $partStream.Flush()
        $partStream.Dispose()
        $partStream = $null
        $totalWatch.Stop()

        $actualHash = Complete-BaixarFile -PartPath $partPath -MetadataPath $metadataPath -FinalPath $finalPath -ExpectedSha256 $Sha256 -Force $Forcar.IsPresent
        $length = (Get-Item -LiteralPath $finalPath).Length
        Write-Host ''
        Write-Host 'Download concluído!' -ForegroundColor Green
        Write-Host "Tamanho: $(Format-BaixarSize -Bytes $length)" -ForegroundColor Green
        Write-Host "SHA-256: $actualHash" -ForegroundColor DarkGray
        Write-Host "Tempo: $($totalWatch.Elapsed.ToString('hh\:mm\:ss'))" -ForegroundColor DarkGray

        return [pscustomobject]@{
            Path        = $finalPath
            Length      = $length
            Sha256      = $actualHash
            Elapsed     = $totalWatch.Elapsed
            Attempts    = $attempt
        }
    }
    finally {
        if ($null -ne $partStream) {
            $partStream.Dispose()
        }
        $client.Dispose()
        Write-Progress -Activity 'Baixar' -Completed
    }
}

Export-ModuleMember -Function Invoke-Baixar
