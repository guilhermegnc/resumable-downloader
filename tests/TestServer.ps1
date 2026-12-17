param(
    [Parameter(Mandatory = $true)][string]$PortFile
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$fileData = New-Object byte[] 131072
$random = [System.Security.Cryptography.RandomNumberGenerator]::Create()
try {
    $random.GetBytes($fileData)
}
finally {
    $random.Dispose()
}
$smallData = [System.Text.Encoding]::UTF8.GetBytes('conteudo-do-servidor')
$newData = [System.Text.Encoding]::UTF8.GetBytes('novo-conteudo-remoto')
$flakyHits = 0
$partialHits = 0
$slowHits = 0

function Send-TestContent {
    param(
        [Parameter(Mandatory = $true)][System.Net.HttpListenerContext]$Context,
        [Parameter(Mandatory = $true)][byte[]]$Data,
        [switch]$SupportRange,
        [string]$ETag = '"v1"'
    )

    $request = $Context.Request
    $response = $Context.Response
    $response.ContentType = 'application/octet-stream'
    $response.Headers.Set('ETag', $ETag)
    $response.Headers.Set('Accept-Ranges', 'bytes')

    if ($request.HttpMethod -eq 'HEAD') {
        $response.ContentLength64 = $Data.Length
        return
    }

    $offset = 0
    $range = $request.Headers['Range']
    if ($SupportRange -and -not [string]::IsNullOrWhiteSpace($range) -and $range -match '^bytes=(\d+)-$') {
        $offset = [long]$Matches[1]
        if ($offset -ge $Data.Length) {
            $response.StatusCode = 416
            $response.Headers.Set('Content-Range', "bytes */$($Data.Length)")
            $response.ContentLength64 = 0
            return
        }
        $response.StatusCode = 206
        $response.Headers.Set('Content-Range', "bytes $offset-$($Data.Length - 1)/$($Data.Length)")
    }

    $length = $Data.Length - $offset
    $response.ContentLength64 = $length
    if ($length -gt 0) {
        $response.OutputStream.Write($Data, $offset, $length)
    }
}

$tcpListener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
$tcpListener.Start()
$port = ([System.Net.IPEndPoint]$tcpListener.LocalEndpoint).Port
$tcpListener.Stop()

$listener = [System.Net.HttpListener]::new()
$listener.Prefixes.Add("http://127.0.0.1:$port/")
try {
    $listener.Start()
    [System.IO.File]::WriteAllText($PortFile, [string]$port)

    while ($listener.IsListening) {
        try {
            $context = $listener.GetContext()
        }
        catch {
            break
        }

        try {
            $path = $context.Request.Url.AbsolutePath
            switch ($path) {
                '/' {
                    $context.Response.Headers.Set('Content-Disposition', 'attachment; filename="servidor.bin"')
                    Send-TestContent -Context $context -Data $smallData
                }
                '/redirect' {
                    $context.Response.StatusCode = 302
                    $context.Response.RedirectLocation = '/file.bin'
                    $context.Response.ContentLength64 = 0
                }
                '/file.bin' {
                    Send-TestContent -Context $context -Data $fileData -SupportRange
                }
                '/resume.bin' {
                    Send-TestContent -Context $context -Data $fileData -SupportRange
                }
                '/ignore-range.bin' {
                    Send-TestContent -Context $context -Data $fileData
                }
                '/changing.bin' {
                    $range = $context.Request.Headers['Range']
                    if (-not [string]::IsNullOrWhiteSpace($range)) {
                        Send-TestContent -Context $context -Data $newData -ETag '"v2"'
                    }
                    else {
                        Send-TestContent -Context $context -Data $fileData -SupportRange -ETag '"v1"'
                    }
                }
                '/bad-range.bin' {
                    if ($context.Request.HttpMethod -eq 'HEAD') {
                        Send-TestContent -Context $context -Data $fileData
                        break
                    }
                    $context.Response.StatusCode = 206
                    $context.Response.Headers.Set('Content-Range', "bytes 0-$($fileData.Length - 1)/$($fileData.Length)")
                    $context.Response.ContentLength64 = $fileData.Length
                    $context.Response.OutputStream.Write($fileData, 0, $fileData.Length)
                }
                '/flaky.bin' {
                    $flakyHits++
                    if ($flakyHits -lt 3) {
                        $context.Response.StatusCode = 500
                        $context.Response.ContentLength64 = 0
                    }
                    else {
                        Send-TestContent -Context $context -Data $smallData
                    }
                }
                '/always-500.bin' {
                    $context.Response.StatusCode = 500
                    $context.Response.ContentLength64 = 0
                }
                '/status/404' {
                    $context.Response.StatusCode = 404
                    $context.Response.ContentLength64 = 0
                }
                '/partial.bin' {
                    $partialHits++
                    if ($partialHits -eq 1) {
                        $context.Response.Headers.Set('ETag', '"v1"')
                        $context.Response.ContentLength64 = $fileData.Length
                        $context.Response.OutputStream.Write($fileData, 0, 4096)
                        $context.Response.OutputStream.Flush()
                        $context.Response.Abort()
                    }
                    else {
                        Send-TestContent -Context $context -Data $fileData -SupportRange
                    }
                }
                '/slow.bin' {
                    $slowHits++
                    $context.Response.ContentLength64 = 4
                    $context.Response.OutputStream.Write([byte[]]@(1, 2), 0, 2)
                    $context.Response.OutputStream.Flush()
                    Start-Sleep -Seconds 3
                    $context.Response.OutputStream.Write([byte[]]@(3, 4), 0, 2)
                }
                default {
                    $context.Response.StatusCode = 404
                    $context.Response.ContentLength64 = 0
                }
            }
        }
        catch {
            if ($context.Response.OutputStream.CanWrite) {
                try {
                    $context.Response.StatusCode = 500
                    $context.Response.ContentLength64 = 0
                }
                catch {
                    Write-Verbose 'O cliente encerrou a conexão antes da resposta de erro.'
                }
            }
        }
        finally {
            try {
                $context.Response.Close()
            }
            catch {
                Write-Verbose 'Uma resposta incompleta foi encerrada conforme o cenário do teste.'
            }
        }
    }
}
finally {
    if ($listener.IsListening) {
        $listener.Stop()
    }
    $listener.Close()
}
