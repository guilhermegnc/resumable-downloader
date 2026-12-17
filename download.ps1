#Requires -Version 5.1

<#
.SYNOPSIS
    Baixa arquivos HTTP/HTTPS com retomada segura e retries limitados.

.DESCRIPTION
    O Baixar grava primeiro em um arquivo .part, valida a resposta do servidor e
    só move o conteúdo para o destino final depois que o download é concluído.
    Arquivos parciais podem ser retomados com os mesmos parâmetros.

.PARAMETER Url
    URL absoluta HTTP ou HTTPS. Se omitida no modo interativo, será solicitada.

.PARAMETER Nome
    Nome do arquivo de saída, sem pastas. Por padrão, é inferido da URL ou do
    cabeçalho Content-Disposition.

.PARAMETER Destino
    Pasta de saída. O padrão é a pasta Downloads do usuário atual.

.PARAMETER Tentativas
    Número máximo de tentativas, incluindo a primeira. Padrão: 5.

.PARAMETER Timeout
    Tempo máximo sem resposta do servidor, em segundos. Não limita a duração
    total de um download que continua recebendo dados. Padrão: 30.

.PARAMETER AtrasoRetry
    Base em segundos para o backoff exponencial entre tentativas. Use 0 nos
    testes ou quando não quiser espera adicional. Padrão: 1.

.PARAMETER VelocidadeMinimaMBs
    Velocidade mínima em MB/s por janela de medição. Use 0 para desativar.
    Padrão: 0.

.PARAMETER JanelaVelocidade
    Duração da janela de velocidade em segundos. Padrão: 90.

.PARAMETER Sha256
    Hash SHA-256 hexadecimal esperado. Se divergir, o .part é preservado e o
    arquivo final não é criado.

.PARAMETER SemRetomada
    Ignora um arquivo .part existente e reinicia o conteúdo.

.PARAMETER Forcar
    Substitui o arquivo final se ele já existir.

.PARAMETER NaoInterativo
    Não faz perguntas. Exige URL e usa download.bin se nenhum nome puder ser
    inferido.

.PARAMETER Help
    Exibe esta ajuda detalhada.

.EXAMPLE
    .\download.ps1 -Url "https://example.com/arquivo.zip"

.EXAMPLE
    .\download.ps1 "https://example.com/arquivo.zip" "backup.zip" "D:\Downloads"

.EXAMPLE
    .\download.ps1 -Url "https://example.com/arquivo.iso" -Sha256 "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

.OUTPUTS
    Nenhum no launcher. A função Invoke-Baixar do módulo retorna um objeto com
    Path, Length, Sha256, Elapsed e Attempts.

.NOTES
    Códigos de saída: 0 = sucesso; 1 = erro; 2 = interrompido pelo usuário.
#>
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
    [switch]$NaoInterativo,
    [switch]$Help
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

if ($Help) {
    Get-Help -Name $PSCommandPath -Detailed
    exit 0
}

try {
    Import-Module (Join-Path $PSScriptRoot 'src\Download.psm1') -Force -ErrorAction Stop
    $null = $PSBoundParameters.Remove('Help')
    $null = Invoke-Baixar @PSBoundParameters
    exit 0
}
catch [System.Management.Automation.PipelineStoppedException] {
    Write-Host ''
    Write-Warning 'Download interrompido. Execute novamente com os mesmos parâmetros para retomar o .part.'
    exit 2
}
catch {
    Write-Host ''
    Write-Host "Falha: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host 'Se houver um arquivo .part, execute novamente com os mesmos parâmetros para tentar retomar.' -ForegroundColor DarkGray
    exit 1
}
