$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$webRoot = Join-Path $root 'web'
$dataFile = Join-Path $root 'cadastros.txt'

if (-not (Test-Path -LiteralPath $dataFile)) {
    New-Item -ItemType File -Path $dataFile | Out-Null
}

function Get-FreePort {
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $port = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
    $listener.Stop()
    return $port
}

function Normalize-Digits([string]$value) {
    return ($value -replace '\D', '')
}

function Format-Cpf([string]$value) {
    $digits = Normalize-Digits $value
    if ($digits.Length -eq 11) {
        return '{0}.{1}.{2}-{3}' -f $digits.Substring(0,3), $digits.Substring(3,3), $digits.Substring(6,3), $digits.Substring(9,2)
    }
    return $value.Trim()
}

function Format-Phone([string]$ddd, [string]$number) {
    $dddDigits = Normalize-Digits $ddd
    $phoneDigits = Normalize-Digits $number
    if ($dddDigits.Length -eq 2 -and $phoneDigits.Length -ge 5) {
        $prefix = $phoneDigits.Substring(0, $phoneDigits.Length - 4)
        $suffix = $phoneDigits.Substring($phoneDigits.Length - 4)
        return "($dddDigits) $prefix-$suffix"
    }
    return (($ddd.Trim() + ' ' + $number.Trim()).Trim())
}

function Read-Records {
    $records = @()
    foreach ($line in @(Get-Content -LiteralPath $dataFile -Encoding UTF8 | Where-Object { $_.Trim() })) {
        if ($line -match '^\s*(\d+)\s*:\s*(.*?)\s*:\s*(.*?)\s*:\s*(.*?)\s*:\s*(?:(.*?)\s*:\s*)?$') {
            $recordId = [int]$matches[1]
            $recordName = $matches[2].Trim()
            $documentText = $matches[3].Trim()
            $phoneText = $matches[4].Trim()
            $createdAt = if ($matches.Count -gt 5) { $matches[5].Trim() } else { '' }
            if ($createdAt -match '^Data n[aã]o registrada$') { $createdAt = '' }
            $type = 'CPF'
            $document = ''
            $documentMissing = $false
            if ($documentText -match '^Documento Ausente ou inv[aá]lido$') {
                $type = 'AUSENTE'
                $documentMissing = $true
            } elseif ($documentText -match '^(CPF|RG|NIS)\s*(.*)$') {
                $type = $matches[1].ToUpperInvariant()
                $document = $matches[2].Trim()
            }

            $phoneMissing = $phoneText -match '^(Sem numero de telefone|TELEFONE AUSENTE OU INV[AÁ]LIDO)$'
            $ddd = ''
            $phone = ''
            if (-not $phoneMissing -and $phoneText -match '^\((\d{2})\)\s*(.*)$') {
                $ddd = $matches[1]
                $phone = $matches[2].Trim()
            } elseif (-not $phoneMissing) {
                $phone = $phoneText
            }

            $records += [pscustomobject]@{
                id = $recordId
                name = $recordName
                documentType = $type
                document = $document
                documentMissing = $documentMissing
                ddd = $ddd
                phone = $phone
                phoneMissing = [bool]$phoneMissing
                createdAt = $createdAt
            }
        }
    }
    return @($records | Sort-Object id)
}

function Write-Records([array]$records) {
    [string[]]$lines = @(foreach ($record in @($records | Sort-Object id)) {
        $id = '{0:D2}' -f [int]$record.id
        $name = ([string]$record.name).Trim()
        if ($record.documentMissing -or $record.documentType -eq 'AUSENTE') {
            $docText = 'Documento Ausente ou inválido'
        } else {
            $docValue = if ($record.documentType -eq 'CPF') { Format-Cpf $record.document } else { ([string]$record.document).Trim() }
            $docText = "$($record.documentType) $docValue".Trim()
        }
        $phoneText = if ($record.phoneMissing) { 'Sem numero de telefone' } else { Format-Phone $record.ddd $record.phone }
        $createdAtText = if ([string]::IsNullOrWhiteSpace([string]$record.createdAt)) { 'Data não registrada' } else { ([string]$record.createdAt).Trim() }
        "$id`: $name`: $docText`: $phoneText`: $createdAtText`:"
    })
    [System.IO.File]::WriteAllLines($dataFile, [string[]]$lines, [System.Text.UTF8Encoding]::new($false))
}

function Send-Response($stream, [int]$status, [string]$contentType, [byte[]]$bytes) {
    $statusText = @{ 200='OK'; 201='Created'; 400='Bad Request'; 403='Forbidden'; 404='Not Found'; 500='Internal Server Error' }[$status]
    $header = "HTTP/1.1 $status $statusText`r`nContent-Type: $contentType`r`nContent-Length: $($bytes.Length)`r`nConnection: close`r`nCache-Control: no-store`r`n`r`n"
    $headerBytes = [System.Text.Encoding]::ASCII.GetBytes($header)
    $stream.Write($headerBytes, 0, $headerBytes.Length)
    if ($bytes.Length) { $stream.Write($bytes, 0, $bytes.Length) }
}

function Send-Json($stream, [int]$status, $payload) {
    $json = $payload | ConvertTo-Json -Depth 6
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    Send-Response $stream $status 'application/json; charset=utf-8' $bytes
}

function Send-File($stream, [string]$path) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        Send-Response $stream 404 'text/plain; charset=utf-8' ([System.Text.Encoding]::UTF8.GetBytes('Arquivo nao encontrado.'))
        return
    }
    $extensions = @{ '.html'='text/html; charset=utf-8'; '.css'='text/css; charset=utf-8'; '.js'='application/javascript; charset=utf-8'; '.ico'='image/x-icon' }
    $ext = [System.IO.Path]::GetExtension($path).ToLowerInvariant()
    $contentType = if ($extensions.ContainsKey($ext)) { $extensions[$ext] } else { 'application/octet-stream' }
    $bytes = [System.IO.File]::ReadAllBytes($path)
    Send-Response $stream 200 $contentType $bytes
}

function Read-Request($client) {
    $stream = $client.GetStream()
    $buffer = New-Object byte[] 8192
    $memory = [System.IO.MemoryStream]::new()
    $headerEnd = -1
    $contentLength = 0
    do {
        $read = $stream.Read($buffer, 0, $buffer.Length)
        if ($read -le 0) { break }
        $memory.Write($buffer, 0, $read)
        $all = $memory.ToArray()
        $text = [System.Text.Encoding]::UTF8.GetString($all)
        if ($headerEnd -lt 0) {
            $headerEnd = $text.IndexOf("`r`n`r`n")
            if ($headerEnd -ge 0) {
                $headerText = $text.Substring(0, $headerEnd)
                if ($headerText -match '(?im)^Content-Length:\s*(\d+)\s*$') { $contentLength = [int]$matches[1] }
            }
        }
    } while ($headerEnd -lt 0 -or $memory.Length -lt ($headerEnd + 4 + $contentLength))

    if ($headerEnd -lt 0) { return $null }
    $requestText = [System.Text.Encoding]::UTF8.GetString($memory.ToArray())
    $headerText = $requestText.Substring(0, $headerEnd)
    $firstLine = ($headerText -split "`r`n")[0]
    if ($firstLine -notmatch '^(GET|POST|PUT|DELETE)\s+([^\s]+)\s+HTTP/') { return $null }
    return [pscustomobject]@{ Method=$matches[1]; Path=([uri]('http://localhost' + $matches[2])).AbsolutePath; Body=$requestText.Substring($headerEnd + 4); Stream=$stream }
}

$port = Get-FreePort
$baseUrl = "http://127.0.0.1:$port/"
$server = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $port)
$server.Start()

Write-Host ''
Write-Host 'Sistema de Cadastro iniciado.' -ForegroundColor Green
Write-Host "Endereco: $baseUrl"
Write-Host 'Mantenha esta janela aberta enquanto estiver usando o sistema.'
Write-Host 'Para encerrar, feche esta janela ou pressione Ctrl+C.'
Start-Process $baseUrl

try {
    while ($true) {
        $client = $server.AcceptTcpClient()
        try {
            $request = Read-Request $client
            if (-not $request) { continue }
            $stream = $request.Stream
            $path = $request.Path

            if ($path -eq '/api/records' -and $request.Method -eq 'GET') {
                Send-Json $stream 200 @{ records = @(Read-Records) }
                continue
            }
            if ($path -eq '/api/records' -and $request.Method -eq 'POST') {
                $body = $request.Body | ConvertFrom-Json
                $records = @(Read-Records)
                $hasValue = -not [string]::IsNullOrWhiteSpace($body.name) -or (-not $body.documentMissing -and -not [string]::IsNullOrWhiteSpace($body.document)) -or (-not $body.phoneMissing -and (-not [string]::IsNullOrWhiteSpace($body.ddd) -or -not [string]::IsNullOrWhiteSpace($body.phone)))
                if (-not $hasValue) { Send-Json $stream 400 @{ error = 'Preencha pelo menos um campo.' }; continue }
                $nextId = if ($records.Count) { [int](($records | Measure-Object id -Maximum).Maximum) + 1 } else { 1 }
                $record = [pscustomobject]@{ id=$nextId; name=([string]$body.name).Trim(); documentType=([string]$body.documentType).ToUpperInvariant(); document=([string]$body.document).Trim(); documentMissing=[bool]$body.documentMissing; ddd=([string]$body.ddd).Trim(); phone=([string]$body.phone).Trim(); phoneMissing=[bool]$body.phoneMissing; createdAt=(Get-Date -Format 'dd/MM/yyyy HH:mm') }
                $records += $record
                Write-Records $records
                Send-Json $stream 201 @{ record=$record }
                continue
            }
            if ($path -match '^/api/records/(\d+)$' -and $request.Method -eq 'PUT') {
                $id = [int]$matches[1]
                $body = $request.Body | ConvertFrom-Json
                $records = @(Read-Records)
                $record = $records | Where-Object id -eq $id | Select-Object -First 1
                if (-not $record) { Send-Json $stream 404 @{ error='Cadastro nao encontrado.' }; continue }
                $record.name=([string]$body.name).Trim(); $record.documentType=([string]$body.documentType).ToUpperInvariant(); $record.document=([string]$body.document).Trim(); $record.documentMissing=[bool]$body.documentMissing; $record.ddd=([string]$body.ddd).Trim(); $record.phone=([string]$body.phone).Trim(); $record.phoneMissing=[bool]$body.phoneMissing
                Write-Records $records
                Send-Json $stream 200 @{ record=$record }
                continue
            }
            if ($path -match '^/api/records/(\d+)$' -and $request.Method -eq 'DELETE') {
                $id = [int]$matches[1]
                $records = @(Read-Records)
                if (-not ($records | Where-Object id -eq $id)) { Send-Json $stream 404 @{ error='Cadastro nao encontrado.' }; continue }
                Write-Records @($records | Where-Object id -ne $id)
                Send-Json $stream 200 @{ ok=$true }
                continue
            }

            $relative = if ($path -eq '/') { 'index.html' } else { $path.TrimStart('/') }
            $filePath = [System.IO.Path]::GetFullPath((Join-Path $webRoot $relative))
            if (-not $filePath.StartsWith([System.IO.Path]::GetFullPath($webRoot), [System.StringComparison]::OrdinalIgnoreCase)) {
                Send-Response $stream 403 'text/plain; charset=utf-8' ([System.Text.Encoding]::UTF8.GetBytes('Acesso negado.')); continue
            }
            Send-File $stream $filePath
        } catch {
            Write-Warning $_.Exception.Message
            try { Send-Json $stream 500 @{ error='O sistema encontrou um problema ao processar esta acao.' } } catch {}
        } finally {
            $client.Close()
        }
    }
} finally {
    $server.Stop()
}
