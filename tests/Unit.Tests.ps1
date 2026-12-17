BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..\src\Download.psm1') -Force
}

Describe 'Validação e sanitização de nomes' {
    It 'Aceita nomes simples e Unicode' {
        InModuleScope Download {
            Test-BaixarFileName -Name 'arquivo.zip' | Should -BeTrue
            Test-BaixarFileName -Name 'Relatório final.pdf' | Should -BeTrue
        }
    }

    It 'Rejeita caminhos, caracteres inválidos e dispositivos reservados' {
        InModuleScope Download {
            $names = @(
                '..\evil.txt',
                '/tmp/evil.txt',
                'pasta/arquivo.txt',
                'arquivo?.txt',
                'arquivo|malware.txt',
                'CON.txt',
                'com1',
                'arquivo.',
                '..',
                ''
            )
            foreach ($name in $names) {
                Test-BaixarFileName -Name $name | Should -BeFalse -Because "o nome '$name' deve ser rejeitado"
            }
        }
    }

    It 'Sanitiza nomes remotos sem permitir path traversal' {
        InModuleScope Download {
            ConvertTo-BaixarSafeFileName -Name '..\..\arquivo?.txt' | Should -Be 'arquivo_.txt'
            ConvertTo-BaixarSafeFileName -Name 'CON.txt' | Should -Be '_CON.txt'
            ConvertTo-BaixarSafeFileName -Name 'arquivo...   ' | Should -Be 'arquivo'
        }
    }

    It 'Limita nomes longos preservando a extensão' {
        InModuleScope Download {
            $name = ConvertTo-BaixarSafeFileName -Name (('a' * 250) + '.bin')
            $name.Length | Should -Be 180
            $name.EndsWith('.bin') | Should -BeTrue
        }
    }
}

Describe 'Descoberta de nome pela URL' {
    It 'Decodifica o formato Base64 compatível com o script original' {
        InModuleScope Download {
            Get-BaixarNameFromUrl -Uri ([Uri]'https://example.com/files/YXJxdWl2by50eHQ') | Should -Be 'arquivo.txt'
        }
    }

    It 'Decodifica caracteres escapados na URL' {
        InModuleScope Download {
            Get-BaixarNameFromUrl -Uri ([Uri]'https://example.com/files/relat%C3%B3rio%20final.pdf') | Should -Be 'relatório final.pdf'
        }
    }

    It 'Não inventa nome para a raiz' {
        InModuleScope Download {
            Get-BaixarNameFromUrl -Uri ([Uri]'https://example.com/') | Should -BeNullOrEmpty
        }
    }
}

Describe 'Retries e utilitários' {
    It 'Permite desativar o atraso' {
        InModuleScope Download {
            Get-BaixarRetryDelay -Attempt 1 -BaseDelay 0 | Should -Be 0
        }
    }

    It 'Respeita Retry-After e limita esperas extremas' {
        InModuleScope Download {
            Get-BaixarRetryDelay -Attempt 1 -BaseDelay 0 -RetryAfter 12 | Should -Be 12
            Get-BaixarRetryDelay -Attempt 1 -BaseDelay 0 -RetryAfter 999 | Should -Be 300
        }
    }

    It 'Aplica backoff dentro do intervalo esperado' {
        InModuleScope Download {
            $delay = Get-BaixarRetryDelay -Attempt 3 -BaseDelay 1
            $delay | Should -BeGreaterOrEqual 4
            $delay | Should -BeLessOrEqual 5
        }
    }

    It 'Formata tamanhos e calcula hash estável da URL' {
        InModuleScope Download {
            Format-BaixarSize -Bytes 0 | Should -Be '0 B'
            Format-BaixarSize -Bytes 1024 | Should -Match '1[,.]0 KB'
            $hash = Get-BaixarUrlHash -Url 'https://example.com/arquivo?token=secreto'
            $hash | Should -Match '^[a-f0-9]{64}$'
            $hash | Should -Not -Match 'secreto'
        }
    }
}

Describe 'Validação inicial do comando' {
    It 'Rejeita protocolos não suportados antes de qualquer download' {
        { Invoke-Baixar -Url 'ftp://example.com/arquivo.bin' -NaoInterativo } | Should -Throw '*HTTP ou HTTPS*'
    }

    It 'Exige URL no modo não interativo' {
        { Invoke-Baixar -NaoInterativo } | Should -Throw '*Informe a URL*'
    }
}
