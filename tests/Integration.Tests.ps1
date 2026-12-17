BeforeAll {
    $ErrorActionPreference = 'Stop'
    Import-Module (Join-Path $PSScriptRoot '..\src\Download.psm1') -Force

    $script:ServerRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("baixar-tests-" + [Guid]::NewGuid().ToString('N'))
    $null = [System.IO.Directory]::CreateDirectory($script:ServerRoot)
    $portFile = Join-Path $script:ServerRoot 'port.txt'
    $stdoutFile = Join-Path $script:ServerRoot 'server.out.log'
    $stderrFile = Join-Path $script:ServerRoot 'server.err.log'
    $serverScript = Join-Path $PSScriptRoot 'TestServer.ps1'

    $script:ServerProcess = Start-Process -FilePath 'powershell.exe' -ArgumentList @(
        '-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', "`"$serverScript`"", '-PortFile', "`"$portFile`""
    ) -PassThru -WindowStyle Hidden -RedirectStandardOutput $stdoutFile -RedirectStandardError $stderrFile

    $ready = $false
    for ($attempt = 0; $attempt -lt 200; $attempt++) {
        if ([System.IO.File]::Exists($portFile)) {
            $ready = $true
            break
        }
        if ($script:ServerProcess.HasExited) {
            break
        }
        Start-Sleep -Milliseconds 100
    }
    if (-not $ready) {
        $details = if ([System.IO.File]::Exists($stderrFile)) { [System.IO.File]::ReadAllText($stderrFile) } else { '' }
        throw "O servidor de teste não iniciou. $details"
    }

    $port = [System.IO.File]::ReadAllText($portFile)
    $script:BaseUrl = "http://127.0.0.1:$port"
    $script:ReferencePath = Join-Path $script:ServerRoot 'reference.bin'
    Invoke-WebRequest -UseBasicParsing -Uri "$script:BaseUrl/file.bin" -OutFile $script:ReferencePath
    $script:ReferenceHash = (Get-FileHash -LiteralPath $script:ReferencePath -Algorithm SHA256).Hash.ToLowerInvariant()

    function Get-TestUrlHash {
        param([string]$Url)
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try {
            return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Url)))).Replace('-', '').ToLowerInvariant()
        }
        finally {
            $sha.Dispose()
        }
    }

    function Write-TestMetadata {
        param(
            [string]$Path,
            [string]$Url,
            [long]$TotalLength,
            [string]$ETag = '"v1"'
        )
        $metadata = @{
            UrlHash = Get-TestUrlHash -Url $Url
            ETag = $ETag
            LastModified = $null
            TotalLength = $TotalLength
            UpdatedAt = [DateTimeOffset]::UtcNow.ToString('o')
        } | ConvertTo-Json
        [System.IO.File]::WriteAllText($Path, $metadata, [System.Text.UTF8Encoding]::new($false))
    }

    function Copy-TestPartial {
        param([string]$Destination, [int]$Length = 4096)
        $bytes = [System.IO.File]::ReadAllBytes($script:ReferencePath)
        $partial = New-Object byte[] $Length
        [Array]::Copy($bytes, $partial, $Length)
        [System.IO.File]::WriteAllBytes($Destination, $partial)
    }
}

AfterAll {
    if ($null -ne $script:ServerProcess -and -not $script:ServerProcess.HasExited) {
        Stop-Process -Id $script:ServerProcess.Id -Force -ErrorAction SilentlyContinue
    }
    if ($null -ne $script:ServerRoot -and [System.IO.Directory]::Exists($script:ServerRoot)) {
        Remove-Item -LiteralPath $script:ServerRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Describe 'Downloader HTTP local' {
    BeforeEach {
        $script:DownloadDir = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N'))
        $null = [System.IO.Directory]::CreateDirectory($script:DownloadDir)
    }

    It 'Baixa um arquivo completo e remove os artefatos temporários' {
        $result = Invoke-Baixar -Url "$script:BaseUrl/file.bin" -Destino $script:DownloadDir -NaoInterativo -AtrasoRetry 0

        $result.Length | Should -Be 131072
        $result.Sha256 | Should -Be $script:ReferenceHash
        Test-Path -LiteralPath $result.Path | Should -BeTrue
        Test-Path -LiteralPath "$($result.Path).part" | Should -BeFalse
        Test-Path -LiteralPath "$($result.Path).part.json" | Should -BeFalse
    }

    It 'Usa Content-Disposition quando a URL não contém nome' {
        $result = Invoke-Baixar -Url "$script:BaseUrl/" -Destino $script:DownloadDir -NaoInterativo -AtrasoRetry 0

        $result.Path | Should -Be (Join-Path $script:DownloadDir 'servidor.bin')
        [System.IO.File]::ReadAllText($result.Path) | Should -Be 'conteudo-do-servidor'
    }

    It 'Segue redirecionamentos' {
        $result = Invoke-Baixar -Url "$script:BaseUrl/redirect" -Nome 'redirect.bin' -Destino $script:DownloadDir -NaoInterativo -AtrasoRetry 0
        $result.Sha256 | Should -Be $script:ReferenceHash
    }

    It 'Retoma um .part com Range validado' {
        $url = "$script:BaseUrl/resume.bin"
        $final = Join-Path $script:DownloadDir 'resume.bin'
        Copy-TestPartial -Destination "$final.part"
        Write-TestMetadata -Path "$final.part.json" -Url $url -TotalLength 131072

        $result = Invoke-Baixar -Url $url -Destino $script:DownloadDir -NaoInterativo -AtrasoRetry 0
        $result.Sha256 | Should -Be $script:ReferenceHash
    }

    It 'Recomeça sem corromper o arquivo quando o servidor ignora Range' {
        $url = "$script:BaseUrl/ignore-range.bin"
        $final = Join-Path $script:DownloadDir 'ignore-range.bin'
        [System.IO.File]::WriteAllBytes("$final.part", [byte[]]@(1, 2, 3, 4))
        Write-TestMetadata -Path "$final.part.json" -Url $url -TotalLength 131072

        $result = Invoke-Baixar -Url $url -Destino $script:DownloadDir -NaoInterativo -AtrasoRetry 0
        $result.Sha256 | Should -Be $script:ReferenceHash
    }

    It 'Recomeça quando If-Range indica que o conteúdo mudou' {
        $url = "$script:BaseUrl/changing.bin"
        $final = Join-Path $script:DownloadDir 'changing.bin'
        Copy-TestPartial -Destination "$final.part"
        Write-TestMetadata -Path "$final.part.json" -Url $url -TotalLength 131072 -ETag '"versao-antiga"'

        $result = Invoke-Baixar -Url $url -Destino $script:DownloadDir -NaoInterativo -AtrasoRetry 0
        [System.IO.File]::ReadAllText($result.Path) | Should -Be 'novo-conteudo-remoto'
    }

    It 'Rejeita Content-Range incorreto e reinicia com segurança' {
        $url = "$script:BaseUrl/bad-range.bin"
        $final = Join-Path $script:DownloadDir 'bad-range.bin'
        Copy-TestPartial -Destination "$final.part"
        Write-TestMetadata -Path "$final.part.json" -Url $url -TotalLength 131072
        $metadataBackup = "$final.part.json.bak"
        [System.IO.File]::WriteAllText($metadataBackup, 'backup-de-metadados-original')

        $result = Invoke-Baixar -Url $url -Destino $script:DownloadDir -NaoInterativo -Tentativas 2 -AtrasoRetry 0
        $result.Attempts | Should -Be 2
        $result.Sha256 | Should -Be $script:ReferenceHash
        [System.IO.File]::ReadAllText($metadataBackup) | Should -Be 'backup-de-metadados-original'
    }

    It 'Finaliza por HTTP 416 quando o .part já está completo' {
        $url = "$script:BaseUrl/resume.bin"
        $final = Join-Path $script:DownloadDir 'resume.bin'
        [System.IO.File]::Copy($script:ReferencePath, "$final.part")
        Write-TestMetadata -Path "$final.part.json" -Url $url -TotalLength 131072

        $result = Invoke-Baixar -Url $url -Destino $script:DownloadDir -NaoInterativo -AtrasoRetry 0
        $result.Sha256 | Should -Be $script:ReferenceHash
    }

    It 'Repete falhas temporárias até obter sucesso' {
        $result = Invoke-Baixar -Url "$script:BaseUrl/flaky.bin" -Destino $script:DownloadDir -NaoInterativo -Tentativas 3 -AtrasoRetry 0
        $result.Attempts | Should -Be 3
        [System.IO.File]::ReadAllText($result.Path) | Should -Be 'conteudo-do-servidor'
    }

    It 'Limita retries em falhas temporárias persistentes' {
        {
            Invoke-Baixar -Url "$script:BaseUrl/always-500.bin" -Destino $script:DownloadDir -NaoInterativo -Tentativas 2 -AtrasoRetry 0 -WarningAction SilentlyContinue
        } | Should -Throw '*HTTP 500*'
        Test-Path -LiteralPath (Join-Path $script:DownloadDir 'always-500.bin') | Should -BeFalse
    }

    It 'Não transforma HTTP 404 em sucesso' {
        {
            Invoke-Baixar -Url "$script:BaseUrl/status/404" -Nome 'ausente.bin' -Destino $script:DownloadDir -NaoInterativo -Tentativas 2 -AtrasoRetry 0
        } | Should -Throw '*HTTP 404*'
        Test-Path -LiteralPath (Join-Path $script:DownloadDir 'ausente.bin') | Should -BeFalse
    }

    It 'Recupera uma resposta interrompida na tentativa seguinte' {
        $result = Invoke-Baixar -Url "$script:BaseUrl/partial.bin" -Destino $script:DownloadDir -NaoInterativo -Tentativas 2 -Timeout 2 -AtrasoRetry 0 -WarningAction SilentlyContinue
        $result.Attempts | Should -Be 2
        $result.Sha256 | Should -Be $script:ReferenceHash
    }

    It 'Valida SHA-256 e preserva o .part quando o hash diverge' {
        $url = "$script:BaseUrl/file.bin"
        $final = Join-Path $script:DownloadDir 'file.bin'
        {
            Invoke-Baixar -Url $url -Destino $script:DownloadDir -NaoInterativo -Sha256 ('0' * 64) -AtrasoRetry 0
        } | Should -Throw '*SHA-256 divergente*'
        Test-Path -LiteralPath $final | Should -BeFalse
        Test-Path -LiteralPath "$final.part" | Should -BeTrue

        $result = Invoke-Baixar -Url $url -Destino $script:DownloadDir -NaoInterativo -Sha256 $script:ReferenceHash -AtrasoRetry 0
        $result.Sha256 | Should -Be $script:ReferenceHash
    }

    It 'Não sobrescreve um destino existente sem -Forcar' {
        $final = Join-Path $script:DownloadDir 'file.bin'
        $existingBackup = "$final.bak"
        [System.IO.File]::WriteAllText($final, 'conteudo-original')
        [System.IO.File]::WriteAllText($existingBackup, 'backup-original')
        {
            Invoke-Baixar -Url "$script:BaseUrl/file.bin" -Destino $script:DownloadDir -NaoInterativo -AtrasoRetry 0
        } | Should -Throw '*já existe*'
        [System.IO.File]::ReadAllText($final) | Should -Be 'conteudo-original'

        $result = Invoke-Baixar -Url "$script:BaseUrl/file.bin" -Destino $script:DownloadDir -NaoInterativo -Forcar -AtrasoRetry 0
        $result.Sha256 | Should -Be $script:ReferenceHash
        [System.IO.File]::ReadAllText($existingBackup) | Should -Be 'backup-original'
    }

    It 'Preserva um .bak existente quando a substituição falha' {
        $final = Join-Path $script:DownloadDir 'file.bin'
        $existingBackup = "$final.bak"
        [System.IO.File]::WriteAllText($final, 'destino-original')
        [System.IO.File]::WriteAllText($existingBackup, 'backup-original')
        $stream = [System.IO.FileStream]::new($final, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            {
                Invoke-Baixar -Url "$script:BaseUrl/file.bin" -Destino $script:DownloadDir -NaoInterativo -Forcar -AtrasoRetry 0
            } | Should -Throw
            [System.IO.File]::ReadAllText($existingBackup) | Should -Be 'backup-original'
            [System.IO.File]::ReadAllText($final) | Should -Be 'destino-original'
            Test-Path -LiteralPath "$final.part" | Should -BeTrue
        }
        finally {
            $stream.Dispose()
        }
    }

    It 'Impede dois processos de escrever no mesmo .part' {
        $final = Join-Path $script:DownloadDir 'file.bin'
        $stream = [System.IO.FileStream]::new("$final.part", [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        try {
            {
                Invoke-Baixar -Url "$script:BaseUrl/file.bin" -Destino $script:DownloadDir -NaoInterativo -AtrasoRetry 0
            } | Should -Throw
        }
        finally {
            $stream.Dispose()
        }
        Test-Path -LiteralPath $final | Should -BeFalse
    }

    It 'Aplica timeout de inatividade sem criar o arquivo final' {
        {
            Invoke-Baixar -Url "$script:BaseUrl/slow.bin" -Destino $script:DownloadDir -NaoInterativo -Tentativas 1 -Timeout 1 -AtrasoRetry 0
        } | Should -Throw '*parou de responder*'
        Test-Path -LiteralPath (Join-Path $script:DownloadDir 'slow.bin') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:DownloadDir 'slow.bin.part') | Should -BeTrue
    }
}
