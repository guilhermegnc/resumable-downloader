# Resumable Downloader

Downloader de arquivos para Windows com **retomada segura**, retries limitados e uma CLI simples. A lógica roda em PowerShell; o `download.bat` mantém a facilidade de dar dois cliques ou chamar o programa pelo Prompt de Comando.

## Recursos

- Download HTTP/HTTPS em streaming, sem carregar o arquivo inteiro na memória.
- Arquivo temporário `.part`: um download incompleto nunca aparece como concluído.
- Retomada com `Range`, `If-Range`, ETag/Last-Modified e validação de `Content-Range`.
- Reinício seguro quando o servidor ignora a retomada ou o conteúdo remoto muda.
- Retries com backoff exponencial, jitter e suporte a `Retry-After`.
- Timeout de inatividade e limite opcional de velocidade mínima.
- Nome automático pela URL, Base64 ou `Content-Disposition`.
- Proteção contra path traversal, nomes reservados e injeção de comandos.
- Verificação opcional de SHA-256.
- Progresso, velocidade, ETA e códigos de saída para automação.
- Bloqueio contra duas execuções gravando no mesmo `.part`.
- Testes unitários e de integração sem depender da internet.

## Requisitos

- Windows 10 ou 11.
- Windows PowerShell 5.1 ou PowerShell 7+.
- Nenhuma dependência externa para baixar arquivos.

## Uso rápido

### Dois cliques

Execute `download.bat`, cole a URL e acompanhe o progresso. Por padrão, o arquivo vai para `%USERPROFILE%\Downloads`.

### Prompt de Comando

```bat
download.bat "https://example.com/arquivo.zip"
```

### PowerShell

```powershell
.\download.ps1 -Url "https://example.com/arquivo.zip"
```

Se a política de execução do computador bloquear scripts locais, o launcher `.bat` usa `ExecutionPolicy Bypass` somente para aquele processo. Nenhuma configuração permanente é alterada.

## Exemplos

Escolher nome e pasta:

```powershell
.\download.ps1 `
  -Url "https://example.com/arquivo.zip" `
  -Nome "backup.zip" `
  -Destino "D:\Downloads"
```

Validar integridade:

```powershell
.\download.ps1 `
  -Url "https://example.com/arquivo.iso" `
  -Sha256 "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
```

Substituir um arquivo final existente:

```powershell
.\download.ps1 -Url "https://example.com/arquivo.zip" -Forcar
```

Executar em automação, sem perguntas e com até três tentativas:

```powershell
.\download.ps1 `
  -Url "https://example.com/arquivo.zip" `
  -Destino ".\downloads" `
  -Tentativas 3 `
  -NaoInterativo
```

Exibir todos os parâmetros:

```powershell
.\download.ps1 -Help
```

## Parâmetros

| Parâmetro | Padrão | Descrição |
|---|---:|---|
| `Url` | — | URL absoluta HTTP/HTTPS. Solicitada no modo interativo. |
| `Nome` | automático | Nome do arquivo, sem pastas. |
| `Destino` | `%USERPROFILE%\Downloads` | Pasta de saída. |
| `Tentativas` | `5` | Total máximo de tentativas, incluindo a primeira. |
| `Timeout` | `30` | Segundos sem resposta antes de falhar; não limita o tempo total do download. |
| `AtrasoRetry` | `1` | Base do backoff em segundos. `0` desativa a espera adicional. |
| `VelocidadeMinimaMBs` | `0` | Velocidade mínima em MB/s; `0` desativa a verificação. |
| `JanelaVelocidade` | `90` | Janela da medição de velocidade, em segundos. |
| `Sha256` | — | Hash hexadecimal esperado com 64 caracteres. |
| `SemRetomada` | desativado | Ignora o `.part` e começa novamente. |
| `Forcar` | desativado | Permite substituir o arquivo final. |
| `NaoInterativo` | desativado | Não faz perguntas; exige URL. |
| `Help` | — | Mostra a ajuda detalhada. |

Os parâmetros `Url`, `Nome` e `Destino` também aceitam as posições 1, 2 e 3, nessa ordem.

## Como a retomada funciona

1. O conteúdo é gravado em `nome.ext.part`.
2. O arquivo `nome.ext.part.json` guarda somente metadados necessários à retomada e um **hash da URL**, não a URL completa.
3. Ao executar novamente com os mesmos parâmetros, o Baixar solicita somente os bytes restantes.
4. `Content-Range` precisa confirmar o offset. Se o servidor responder `200 OK` ou o validador mudar, o parcial é sobrescrito do início em vez de ser misturado com outro conteúdo.
5. Após validar tamanho e SHA-256, o `.part` é movido para o nome final e os metadados são removidos.

Se uma URL assinada mudar, o download recomeça por segurança. Para reutilizar um parcial, use a mesma URL, nome e pasta. A opção `-SemRetomada` força um novo início.

## Erros e retries

- **Repetidos:** falhas de conexão/leitura, timeouts e HTTP 408, 429 e 5xx.
- **Não repetidos:** URLs inválidas, erros locais de escrita e demais respostas 4xx.
- **Mensagens específicas:** HTTP 401/403 podem indicar autenticação ou link expirado; 404/410 indicam conteúdo indisponível.
- `Retry-After` é respeitado, com espera máxima de 300 segundos por tentativa.

| Código | Significado |
|---:|---|
| `0` | Download concluído. |
| `1` | Erro de validação, rede, HTTP, integridade ou escrita. |
| `2` | Interrompido pelo usuário no launcher PowerShell. |

Após uma interrupção ou falha recuperável, execute novamente com os mesmos parâmetros para tentar retomar.

## Desenvolvimento e testes

Os testes usam [Pester 5](https://pester.dev/) e um `HttpListener` local. Nenhum arquivo é baixado da internet durante a suíte.

```powershell
Install-Module Pester -Scope CurrentUser
Invoke-Pester -Path .\tests -Output Detailed
```

Cobertura dos testes:

- Sanitização de nomes e prevenção de path traversal.
- URLs Base64 e Unicode.
- Backoff e utilitários.
- Download, redirect e `Content-Disposition`.
- Retomada, HTTP 416, `Range` ignorado e conteúdo alterado.
- Falhas temporárias, resposta incompleta e timeout.
- SHA-256, sobrescrita e bloqueio do `.part`.

Validação de sintaxe e PSScriptAnalyzer também rodam no GitHub Actions para Windows PowerShell 5.1 e PowerShell 7.

## Estrutura

```text
resumable-downloader/
├── .github/workflows/ci.yml  # CI em Windows
├── src/Download.psm1           # Núcleo do downloader
├── tests/                    # Pester + servidor HTTP local
├── download.ps1                # CLI e ajuda
├── download.bat                # Launcher para Prompt/dois cliques
└── README.md
```

## Limitações

- Um arquivo por execução; não há download paralelo por segmentos.
- Não gerencia cookies, login em sites ou desafios de navegador.
- A retomada depende do servidor oferecer respostas HTTP consistentes; sem isso, o conteúdo é reiniciado com segurança.

## Licença

Distribuído sob a [licença MIT](LICENSE).
