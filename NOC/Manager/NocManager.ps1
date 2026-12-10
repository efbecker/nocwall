<#
  NocManager.ps1 - Scry / Video Wall: gerenciador web do video wall do NOC ("Veja o topo da operacao")
  - Servidor HTTPS (HttpListener) com login, papeis e auditoria
  - Le/grava C:\NOC\paineis.json (paineis + cenarios)
  - Troca links na hora via porta de depuracao do Chrome (127.0.0.1:9300-9309)

  Uso normal (via tarefa agendada criada pelo instalador):
    powershell -ExecutionPolicy Bypass -File C:\NOC\Manager\NocManager.ps1
  Criar/redefinir um admin:
    powershell -ExecutionPolicy Bypass -File C:\NOC\Manager\NocManager.ps1 -NovoAdmin admin
  Gerar o codigo do assistente de configuracao (so enquanto nao existe nenhum usuario):
    powershell -ExecutionPolicy Bypass -File C:\NOC\Manager\NocManager.ps1 -NovoCodigo

  Sem nenhum usuario cadastrado, o servidor sobe em MODO DE CONFIGURACAO: a pagina inicial vira um
  assistente que pede o codigo de uso unico (setup.json), cria o admin, registra a tarefa da parede e,
  se pedido, ativa o logon automatico do Windows. Concluido, o assistente some.

  Arquivo em ASCII de proposito (PowerShell 5.1 le UTF-8 sem BOM como ANSI).
#>
param(
  [string]$Root     = "C:\NOC",
  [string]$Prefix   = "https://+:443/",
  [string]$PublicUrl = "",                 # endereco oficial (ex.: https://scry.armazem.cloud); destino dos redirecionamentos
  [string]$ExtraPrefixes = "",             # ex.: "http://+:80/,https://+:8443/" - tudo que chegar por eles e redirecionado
  [string]$AllowFrom = "10.0.0.0/8,172.16.0.0/12,192.168.0.0/16",   # so redes internas (alem de localhost)
  [string]$WallTask = "NOC-VideoWall",
  [int]$MaxMemMB    = 800,
  [string]$NovoAdmin,
  [switch]$NovoCodigo
)

$ErrorActionPreference = 'Stop'
$Version     = '1.15.2'
$ManagerDir  = Join-Path $Root 'Manager'
$PauseFile   = Join-Path $Root 'pausado.json'     # existe = parede pausada (Start-Wall.ps1 respeita)
$LayoutFile  = Join-Path $Root 'layout.json'      # gravado pelo Start-Wall.ps1 (telas e blocos reais)
$CfgFile     = Join-Path $Root 'paineis.json'
$UsersFile   = Join-Path $ManagerDir 'users.json'
$AuditFile   = Join-Path $ManagerDir 'audit.log'
$WwwDir      = Join-Path $ManagerDir 'www'
$ProfilesDir = Join-Path $Root 'profiles'
$ManutStateFile = Join-Path $ManagerDir 'manutencao-estado.json'
$SetupFile   = Join-Path $ManagerDir 'setup.json'                # codigo do assistente (so o hash)   # data da ultima reabertura diaria
$StartedAt   = Get-Date
$BasePort    = 9300
$MaxPanels   = 40                                   # portas de depuracao 9300-9339
# Quantos paineis a parede tem: um por bloco do layout.json (cada monitor do Windows vira 1 ou mais
# blocos). Sem layout.json ainda (instalacao nova), 10. Se o layout mudar, o gerenciador reinicia.
function Get-LayoutPanelCount {
  try {
    if (Test-Path $LayoutFile) {
      $k = @((Get-Content -Path $LayoutFile -Raw -Encoding UTF8 | ConvertFrom-Json).tiles).Count
      if ($k -ge 1) { return [math]::Min($k, $MaxPanels) }
    }
  } catch {}
  return 10
}
$PanelCount  = Get-LayoutPanelCount
$LayoutCheck = Get-Date
$SessionHours = 12
$RoleRank    = @{ visualizador = 1; operador = 2; admin = 3 }

# Chamadas locais (CDP em 127.0.0.1) nunca devem passar por proxy
[Net.WebRequest]::DefaultWebProxy = New-Object Net.WebProxy

# ---------------------------------------------------------------- endereco oficial e redes permitidas
$MainPort = ([Uri]($Prefix -replace '\+|\*', 'localhost')).Port

$AllowNets = @(foreach ($c in ($AllowFrom -split ',')) {
  $c = $c.Trim(); if (-not $c) { continue }
  $parts = $c -split '/'; $bits = if ($parts.Count -gt 1) { [int]$parts[1] } else { 32 }
  if ($bits -lt 0 -or $bits -gt 32) { throw "Rede invalida em -AllowFrom: $c" }
  $b = [Net.IPAddress]::Parse($parts[0]).GetAddressBytes(); [Array]::Reverse($b)
  # mascara sem literais hex (no PS 5.1, 0xFFFFFFFF vira -1): 2^32 - 2^(32-bits)
  $mask = [uint32]([uint64]4294967296 - [uint64][math]::Pow(2, 32 - $bits))
  [pscustomobject]@{ net = [uint32]([BitConverter]::ToUInt32($b, 0) -band $mask); mask = $mask }
})
# Vale mesmo com o firewall do Windows desligado: IP fora das redes internas recebe 403.
function Test-IpAllowed([Net.IPAddress]$Ip) {
  if ($Ip.IsIPv4MappedToIPv6) { $Ip = $Ip.MapToIPv4() }
  if ([Net.IPAddress]::IsLoopback($Ip)) { return $true }
  if ($Ip.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetworkV6) {
    # IPv6 so local: link-local (fe80::/10), site-local e ULA (fc00::/7)
    return ($Ip.IsIPv6LinkLocal -or $Ip.IsIPv6SiteLocal -or (($Ip.GetAddressBytes()[0] -band 0xFE) -eq 0xFC))
  }
  $b = $Ip.GetAddressBytes(); [Array]::Reverse($b); $n = [BitConverter]::ToUInt32($b, 0)
  foreach ($a in $AllowNets) { if ($null -ne $a.mask -and [uint32]($n -band $a.mask) -eq $a.net) { return $true } }
  return $false       # sem redes validas: so localhost passa (falha fechada)
}

# ---------------------------------------------------------------- utilidades
function Read-JsonFile([string]$Path) {
  if (-not (Test-Path $Path)) { return $null }
  return (Get-Content -Path $Path -Raw -Encoding UTF8 | ConvertFrom-Json)
}

function Write-JsonFile([string]$Path, $Obj) {
  $text = ConvertTo-Json -InputObject $Obj -Depth 20
  $tmp  = "$Path.tmp"
  [IO.File]::WriteAllText($tmp, $text, (New-Object Text.UTF8Encoding $false))
  if (Test-Path $Path) { [IO.File]::Replace($tmp, $Path, [NullString]::Value) } else { [IO.File]::Move($tmp, $Path) }
}

function Write-Audit([string]$User, [string]$Ip, [string]$Action, [string]$Detail) {
  $line = "{0} | {1} | {2} | {3} | {4}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $User, $Ip, $Action, ($Detail -replace '[\r\n]', ' ')
  [IO.File]::AppendAllText($AuditFile, $line + "`r`n", (New-Object Text.UTF8Encoding $false))
}

function Copy-Deep($Obj) {
  return (ConvertTo-Json -InputObject $Obj -Depth 20 | ConvertFrom-Json)
}

# ---------------------------------------------------------------- senhas (PBKDF2-SHA256)
function New-PasswordHash([string]$Plain) {
  $salt = New-Object byte[] 16
  [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($salt)
  $iter = 120000
  $kdf  = New-Object Security.Cryptography.Rfc2898DeriveBytes($Plain, $salt, $iter, [Security.Cryptography.HashAlgorithmName]::SHA256)
  $hash = $kdf.GetBytes(32)
  return "pbkdf2-sha256`$$iter`$$([Convert]::ToBase64String($salt))`$$([Convert]::ToBase64String($hash))"
}

function Test-PasswordHash([string]$Plain, [string]$Stored) {
  $parts = $Stored -split '\$'
  if ($parts.Count -ne 4 -or $parts[0] -ne 'pbkdf2-sha256') { return $false }
  $iter = [int]$parts[1]; $salt = [Convert]::FromBase64String($parts[2]); $want = [Convert]::FromBase64String($parts[3])
  $kdf  = New-Object Security.Cryptography.Rfc2898DeriveBytes($Plain, $salt, $iter, [Security.Cryptography.HashAlgorithmName]::SHA256)
  $got  = $kdf.GetBytes($want.Length)
  $diff = 0
  for ($i = 0; $i -lt $want.Length; $i++) { $diff = $diff -bor ($want[$i] -bxor $got[$i]) }
  return ($diff -eq 0)
}

function New-Token {
  $b = New-Object byte[] 32
  [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b)
  return (($b | ForEach-Object { $_.ToString('x2') }) -join '')
}

# ---------------------------------------------------------------- usuarios
function Get-Users {
  $u = Read-JsonFile $UsersFile
  if (-not $u) { $u = [pscustomobject]@{ usuarios = @() } }
  $u.usuarios = @($u.usuarios)
  return $u
}
function Save-Users($u) { Write-JsonFile $UsersFile $u }

function Test-NewPassword([string]$p) {
  if ($p.Length -lt 10) { return "A senha precisa ter pelo menos 10 caracteres." }
  return $null
}

# ---------------------------------------------------------------- configuracao inicial (assistente web)
function Test-SetupPending { return (-not @((Get-Users).usuarios | Where-Object { $_.ativo }).Count) }
function Format-SetupCode([string]$c) { return ($c.ToUpper() -replace '[^A-Z0-9]', '') }

if ($NovoCodigo) {
  if (-not (Test-SetupPending)) { throw "Ja existe usuario cadastrado: a configuracao inicial ja foi feita. Entre pela pagina com o admin." }
  if (-not (Test-Path $ManagerDir)) { New-Item -ItemType Directory -Path $ManagerDir -Force | Out-Null }
  $alfa = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'          # 32 simbolos, sem 0/O e 1/I
  $rb = New-Object byte[] 8
  [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($rb)
  $code = -join ($rb | ForEach-Object { $alfa[$_ % 32] })
  Write-JsonFile $SetupFile ([pscustomobject]@{
    hash = (New-PasswordHash $code); criado = (Get-Date -Format s); expira = (Get-Date).AddHours(24).ToString('s') })
  Write-Audit "console" "local" "SETUP_CODIGO_GERADO" "valido por 24 h"
  Write-Output ("CODIGO=" + $code.Substring(0, 4) + '-' + $code.Substring(4))
  return
}

# ---------------------------------------------------------------- modo: criar admin
if ($NovoAdmin) {
  if ($NovoAdmin -notmatch '^[A-Za-z0-9._-]{3,32}$') { throw "Usuario invalido (3-32: letras, numeros, . _ -)" }
  if (-not (Test-Path $ManagerDir)) { New-Item -ItemType Directory -Path $ManagerDir -Force | Out-Null }
  $s1 = Read-Host "Senha para '$NovoAdmin' (min. 10 caracteres)" -AsSecureString
  $s2 = Read-Host "Repita a senha" -AsSecureString
  $toPlain = { param($s) [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($s)) }
  $p1 = & $toPlain $s1; $p2 = & $toPlain $s2
  if ($p1 -ne $p2) { throw "As senhas nao conferem." }
  $err = Test-NewPassword $p1; if ($err) { throw $err }
  $users = Get-Users
  $users.usuarios = @($users.usuarios | Where-Object { $_.usuario -ne $NovoAdmin })
  $users.usuarios += [pscustomobject]@{
    usuario = $NovoAdmin; nome = "Administrador"; papel = "admin"; ativo = $true
    hash = (New-PasswordHash $p1); criado = (Get-Date -Format s)
  }
  Save-Users $users
  Write-Audit "console" "local" "ADMIN_DEFINIDO" "usuario=$NovoAdmin"
  Write-Host "Admin '$NovoAdmin' gravado em $UsersFile"
  return
}

# ---------------------------------------------------------------- configuracao (paineis/cenarios)
function Get-Config {
  $c = Read-JsonFile $CfgFile
  if (-not $c) { throw "Arquivo $CfgFile nao encontrado." }
  $c.paineis  = @($c.paineis | Sort-Object { [int]$_.n })
  $c.cenarios = @($c.cenarios)
  if (-not $c.PSObject.Properties['biblioteca']) {
    # primeira vez: a biblioteca nasce com os links ja usados nos paineis e cenarios
    $seen = @{}; $lib = @()
    foreach ($p in @($c.paineis) + @($c.cenarios | ForEach-Object { $_.paineis })) {
      if ($p -and $p.url -and -not $seen.ContainsKey([string]$p.url)) {
        $seen[[string]$p.url] = 1
        # id derivado do link (e nao aleatorio): enquanto ninguem salvar, cada leitura gera os MESMOS ids,
        # senao o id que a pagina mostra nao existe mais na hora de remover/editar (erro 'Item inexistente')
        $lib += [pscustomobject]@{ id = (Get-StableLibId ([string]$p.url)); nome = [string]$p.nome; url = [string]$p.url }
      }
    }
    $c | Add-Member -NotePropertyName biblioteca -NotePropertyValue $lib
  }
  $c.biblioteca = @($c.biblioteca)
  if (-not $c.PSObject.Properties['mosaico']) { $c | Add-Member -NotePropertyName mosaico -NotePropertyValue @() }
  $c.mosaico = @($c.mosaico | Where-Object { $_ })
  if (-not $c.PSObject.Properties['cenarioAtivo']) { $c | Add-Member -NotePropertyName cenarioAtivo -NotePropertyValue $null }
  if (-not $c.PSObject.Properties['manutencao']) {
    $c | Add-Member -NotePropertyName manutencao -NotePropertyValue ([pscustomobject]@{ autoCorrigir = $true; congeladoMin = 15; reabrirHora = '04:00' })
  }
  if (-not $c.PSObject.Properties['rodizio'] -or -not $c.rodizio) { $c | Add-Member -NotePropertyName rodizio -NotePropertyValue (New-RotDefault) -Force }
  $def = New-RotDefault          # versao antiga do arquivo: completa o que faltar
  foreach ($pr in $def.PSObject.Properties) { if (-not $c.rodizio.PSObject.Properties[$pr.Name]) { $c.rodizio | Add-Member -NotePropertyName $pr.Name -NotePropertyValue $pr.Value } }
  if (-not $c.rodizio.agenda) { $c.rodizio.agenda = $def.agenda }
  foreach ($pr in $def.agenda.PSObject.Properties) { if (-not $c.rodizio.agenda.PSObject.Properties[$pr.Name]) { $c.rodizio.agenda | Add-Member -NotePropertyName $pr.Name -NotePropertyValue $pr.Value } }
  $c.rodizio.itens = @($c.rodizio.itens | Where-Object { $_ })
  $c.rodizio.agenda.dias = @($c.rodizio.agenda.dias | Where-Object { $null -ne $_ })
  return $c
}

# ---------------------------------------------------------------- rodizio de cenarios (config)
# cfg.rodizio = { ativo; pausado; padraoSeg; itens = @({ id; seg (0 = padrao) }); preCarregar;
#                 segurarVermelho; vermelhoPct; segurarMaxMin; agenda = { ativo; inicio; fim; dias = @(0..6); foraCenario } }
function New-RotDefault {
  return [pscustomobject]@{
    ativo = $false; pausado = $false; padraoSeg = 300; itens = @(); preCarregar = $true
    segurarVermelho = $false; vermelhoPct = 3; segurarMaxMin = 30
    agenda = [pscustomobject]@{ ativo = $false; inicio = '07:00'; fim = '19:00'; dias = @(1, 2, 3, 4, 5); foraCenario = '' }
  }
}

# A parede esta diferente do cenario ativo (alteracoes nao salvas)? Mesma regra da tela.
function Get-PanelsSig($Lista) {
  $inv = [Globalization.CultureInfo]::InvariantCulture
  return ((@($Lista) | Where-Object { $_ } | Sort-Object { [int]$_.n } | ForEach-Object {
    [string]::Format($inv, '{0}|{1}|{2}|{3}', [int]$_.n, [string]$_.nome, [string]$_.url, [double]$_.zoom) }) -join "`n")
}
function Get-MosaicSigUi($Mosaic) {
  return ((@($Mosaic) | Where-Object { $_ } | Sort-Object { [int]$_.n } | ForEach-Object {
    $e = if ($_.escala) { [string]$_.escala } else { 'ampliar' }
    "$([int]$_.n):$((@($_.paineis) | ForEach-Object { [int]$_ } | Sort-Object) -join ',')|$e" }) -join ';')
}
function Test-ScenarioModified($c) {
  $cen = @($c.cenarios) | Where-Object { $_ -and [string]$_.id -eq [string]$c.cenarioAtivo } | Select-Object -First 1
  if (-not $cen) { return $false }
  if ((Get-MosaicSigUi (Get-Mosaic $cen)) -ne (Get-MosaicSigUi (Get-Mosaic $c))) { return $true }
  # so contam os paineis que o cenario define (os outros ficam como estao ao aplicar)
  foreach ($np in @($cen.paineis)) {
    if (-not $np) { continue }
    $p = @($c.paineis) | Where-Object { $_ -and [int]$_.n -eq [int]$np.n } | Select-Object -First 1
    if (-not $p -or (Get-PanelsSig @($p)) -ne (Get-PanelsSig @($np))) { return $true }
  }
  return $false
}

# Copia leve do rodizio + nomes dos cenarios (o laco principal confere a cada 5 s sem ler o paineis.json)
function Update-RotCache($c) {
  $r = $c.rodizio; if (-not $r) { $r = New-RotDefault }
  $nomes = @{}; foreach ($x in @($c.cenarios)) { if ($x) { $nomes[[string]$x.id] = [string]$x.nome } }
  $itens = @(foreach ($i in @($r.itens)) { if ($i -and $nomes.ContainsKey([string]$i.id)) { [pscustomobject]@{ id = [string]$i.id; seg = [int]$i.seg } } })
  $script:RotCfg = @{
    ativo = [bool]$r.ativo; pausado = [bool]$r.pausado; padraoSeg = [math]::Max(30, [int]$r.padraoSeg); itens = $itens
    preCarregar = [bool]$r.preCarregar; segurarVermelho = [bool]$r.segurarVermelho
    vermelhoPct = [double]$r.vermelhoPct; segurarMaxMin = [int]$r.segurarMaxMin
    agenda = $r.agenda; nomes = $nomes; cenarioAtivo = [string]$c.cenarioAtivo
    modificado = $(try { [bool](Test-ScenarioModified $c) } catch { $false })
  }
  $Cache['rotRed'] = [bool]($r.ativo -and $r.segurarVermelho)
}

# Manutencao automatica em vigor -> cache lido pelo worker
function Update-ManutCache($c) {
  $m = $c.manutencao
  $Cache['manut'] = @{ auto = [bool]$m.autoCorrigir; congeladoMin = [int]$m.congeladoMin; reabrirHora = [string]$m.reabrirHora }
}

# Proxima reabertura diaria (texto) ou $null
function Get-NextReopen {
  $m = $Cache['manut']
  if (-not $m -or [string]$m.reabrirHora -notmatch '^([01]\d|2[0-3]):([0-5]\d)$') { return $null }
  $alvo = (Get-Date).Date.AddHours([int]$Matches[1]).AddMinutes([int]$Matches[2])
  if ($Cache['reabertoEm'] -eq (Get-Date).ToString('yyyy-MM-dd') -or $alvo.AddMinutes(30) -le (Get-Date)) { $alvo = $alvo.AddDays(1) }
  return $alvo.ToString('s')
}

# Resumo para monitoracao (Zabbix): sem sessao, so rede interna; sem links nem nomes de dashboards
function Get-Health {
  $abs = $Cache['absorvidos']; if (-not $abs) { $abs = @{} }
  $vis = Get-VisiblePanels
  $grupos = @{ offline = @(); naoResponde = @(); erro = @(); login = @(); travado = @(); naoEncontrado = @() }
  $online = 0
  foreach ($n in $vis) {
    $st = $Cache["st$n"]; if ($st -and $st.online) { $online++ }
    $al = $Cache["al$n"]; if ($al -and $grupos.ContainsKey($al.estado)) { $grupos[$al.estado] += $n }
  }
  $pz = Get-Pause; $pc = $Cache['pc']; $cert = $Cache['cert']
  $ram = if ($pc -and $pc.memTotalMB) { [int][math]::Round((1 - $pc.memLivreMB / $pc.memTotalMB) * 100) } else { $null }
  $prob = @()
  $wd = $null; try { $wd = Get-WallDiag } catch {}
  if ($wd -and $wd.problema) { $prob += $wd.msg }
  if ($grupos.offline.Count)     { $prob += "painel(is) $($grupos.offline -join ',') fechado(s)" }
  if ($grupos.naoResponde.Count) { $prob += "painel(is) $($grupos.naoResponde -join ',') sem resposta" }
  if ($grupos.login.Count)       { $prob += "painel(is) $($grupos.login -join ',') na tela de login" }
  if ($grupos.erro.Count)        { $prob += "painel(is) $($grupos.erro -join ',') com erro de rede" }
  if ($grupos.travado.Count)     { $prob += "painel(is) $($grupos.travado -join ',') com imagem congelada" }
  if ($grupos.naoEncontrado.Count) { $prob += "painel(is) $($grupos.naoEncontrado -join ',') com 'nao encontrado' do Grafana" }
  if ($null -ne $ram -and $ram -gt 90) { $prob += "RAM do PC em $ram%" }
  if ($cert -and $cert.dias -lt 30) { $prob += "certificado vence em $($cert.dias) dias" }
  $grave = $grupos.offline.Count + $grupos.naoResponde.Count + $grupos.login.Count
  $codigo = if ($grave -or ($null -ne $ram -and $ram -gt 90) -or ($cert -and $cert.dias -lt 7)) { 2 } elseif ($prob.Count) { 1 } else { 0 }
  if ($pz) { $prob += "parede pausada por $($pz.por)" }
  return [ordered]@{
    versao = $Version; agora = (Get-Date -Format s)
    codigo = $codigo; status = @('ok', 'alerta', 'critico')[$codigo]; resumo = $(if ($prob.Count) { $prob -join '; ' } else { 'ok' })
    parede = [ordered]@{
      pausada = [bool]$pz; pausaAte = $(if ($pz) { $pz.ate } else { $null })
      problema = $(if ($wd) { $wd.problema } else { $null })
      janelas = $vis.Count; online = $online; mescladas = $abs.Count
      offline = @($grupos.offline); naoResponde = @($grupos.naoResponde); login = @($grupos.login); erro = @($grupos.erro); travado = @($grupos.travado); naoEncontrado = @($grupos.naoEncontrado)
    }
    pc = $(if ($pc) { [ordered]@{ ramPct = $ram; cpu = $pc.cpu; chromeMB = $pc.chromeMB; uptimeH = $pc.uptimeH } } else { $null })
    gerenciador = [ordered]@{ memMB = $(if ($pc) { $pc.managerMB } else { $null }); uptimeMin = [int]((Get-Date) - $StartedAt).TotalMinutes; reiniciosMemoria24h = [int]$Cache['reinicios24h'] }
    certificado = $cert
    manutencao = [ordered]@{ autoCorrigir = [bool]$Cache['manut'].auto; reabertoEm = $Cache['reabertoEm']; proximaReabertura = (Get-NextReopen) }
  }
}
function New-LibId { return ('b' + ([guid]::NewGuid().ToString('N').Substring(0, 10))) }
function Get-StableLibId([string]$Url) {
  $sha = [Security.Cryptography.SHA1]::Create()
  try { $h = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Url)) } finally { $sha.Dispose() }
  return ('b' + (-join ($h[0..4] | ForEach-Object { $_.ToString('x2') })))
}
function Save-Config($c) { try { [void](Repair-GrafanaOrgIds $c) } catch {}; Write-JsonFile $CfgFile $c; Update-EmptyCache $c; Update-RotCache $c }
# Paineis sem dashboard (monitor novo, ainda vazio): sem janela de proposito - sem alerta, sem vigia, sem reabrir
# Paineis desativados pelo admin (bloco que nao existe na parede fisica, ex.: metade de uma saida 4K
# que so alimenta 2 monitores): nunca abrem e entram como vazios para o vigia.
function Get-Disabled($c) {
  $d = @{}
  if ($c -and $c.PSObject.Properties['desativados']) {
    foreach ($x in @($c.desativados)) { $k = -1; if ([int]::TryParse([string]$x, [ref]$k) -and $k -ge 0) { $d[$k] = $true } }
  }
  return $d
}
function Update-EmptyCache($c) {
  $com = @{}; foreach ($p in @($c.paineis)) { if ($p -and [string]$p.url) { $com[[int]$p.n] = 1 } }
  $des = Get-Disabled $c
  $v = @{}; for ($i = 0; $i -lt $PanelCount; $i++) { if (-not $com.ContainsKey($i) -or $des.ContainsKey($i)) { $v[$i] = $true } }
  $Cache['vazios'] = $v
  $Cache['desativados'] = $des
  $u = @{}; foreach ($p in @($c.paineis)) { if ($p -and [string]$p.url) { $u[[int]$p.n] = [string]$p.url } }
  $Cache['urls'] = $u               # link de cada painel (o login automatico reabre o painel nele)
}

# ---------------------------------------------------------------- mosaico (paineis mesclados)
# cfg.mosaico = @( { n = <ancora>; paineis = @(4,5,6,7); w = 3840; h = 2160; escala = 'ampliar'|'espaco' } )
# O ancora (bloco do canto superior esquerdo) ocupa a area toda; os outros ficam com a janela fechada.
function Get-Tiles {
  $lay = $null; try { $lay = Read-JsonFile $LayoutFile } catch {}
  if ($lay -and @($lay.tiles).Count -ge 1) {
    return @($lay.tiles | Select-Object -First $PanelCount | ForEach-Object { [pscustomobject]@{ n = [int]$_.n; x = [int]$_.x; y = [int]$_.y; w = [int]$_.w; h = [int]$_.h } })
  }
  return @(for ($i = 0; $i -lt $PanelCount; $i++) { [pscustomobject]@{ n = $i; x = [int][math]::Floor($i / 2) * 1920; y = ($i % 2) * 1080; w = 1920; h = 1080 } })
}
function Get-Mosaic($c) {
  if ($c -and $c.PSObject.Properties['mosaico']) { return @($c.mosaico | Where-Object { $_ }) }
  return @()
}
function Get-AreaSig($a) { return "$([int]$a.n):$((@($a.paineis) | ForEach-Object { [int]$_ } | Sort-Object) -join ',')|$($a.escala)" }
function Get-MosaicSig($Mosaic) { return ((@($Mosaic) | Sort-Object { [int]$_.n } | ForEach-Object { Get-AreaSig $_ }) -join ';') }
# painel absorvido -> ancora
function Get-AbsorbedMap($Mosaic) {
  $m = @{}
  foreach ($a in @($Mosaic)) { foreach ($p in @($a.paineis)) { if ([int]$p -ne [int]$a.n) { $m[[int]$p] = [int]$a.n } } }
  return $m
}

# Valida uma selecao e devolve a area (retangulo exato de blocos) ou o erro.
# Selecionar um ancora inclui a area inteira dele (permite aumentar um mosaico existente).
function Resolve-MergeArea($Tiles, $Mosaic, [int[]]$Sel, [string]$Escala) {
  $byN = @{}; foreach ($t in $Tiles) { $byN[[int]$t.n] = $t }
  $areaOf = @{}; foreach ($a in @($Mosaic)) { foreach ($p in @($a.paineis)) { $areaOf[[int]$p] = $a } }
  $cells = @{}
  foreach ($n in $Sel) {
    if (-not $byN.ContainsKey($n)) { return @{ erro = "Painel $n inexistente." } }
    if ($areaOf.ContainsKey($n)) { foreach ($p in @($areaOf[$n].paineis)) { $cells[[int]$p] = 1 } } else { $cells[$n] = 1 }
  }
  if ($cells.Count -lt 2) { return @{ erro = 'Selecione pelo menos 2 paineis.' } }
  $ts = @(foreach ($k in $cells.Keys) { $byN[$k] })
  $x0 = [long]::MaxValue; $y0 = [long]::MaxValue; $x1 = [long]::MinValue; $y1 = [long]::MinValue; [long]$soma = 0
  foreach ($t in $ts) {
    $x0 = [math]::Min($x0, [long]$t.x); $y0 = [math]::Min($y0, [long]$t.y)
    $x1 = [math]::Max($x1, [long]($t.x + $t.w)); $y1 = [math]::Max($y1, [long]($t.y + $t.h))
    $soma += [long]$t.w * [long]$t.h
  }
  foreach ($t in $Tiles) {
    $dentro = ($t.x -ge $x0) -and ($t.y -ge $y0) -and (($t.x + $t.w) -le $x1) -and (($t.y + $t.h) -le $y1)
    if ($dentro -and -not $cells.ContainsKey([int]$t.n)) {
      $ref = if ($areaOf.ContainsKey([int]$t.n)) { "o painel $($areaOf[[int]$t.n].n) (mesclado)" } else { "o painel $($t.n)" }
      return @{ erro = "A selecao nao forma um retangulo: inclua tambem $ref." }
    }
  }
  # folga de ate 8 px entre telas (o Windows as vezes deixa 1 px entre monitores no arranjo)
  if ([math]::Abs(($x1 - $x0) * ($y1 - $y0) - $soma) -gt 8 * (($x1 - $x0) + ($y1 - $y0))) { return @{ erro = 'A selecao nao forma um retangulo.' } }
  $anc = $ts | Where-Object { $_.x -eq $x0 -and $_.y -eq $y0 } | Select-Object -First 1
  if (-not $anc) { return @{ erro = 'A selecao nao forma um retangulo.' } }
  if ($Escala -ne 'espaco') { $Escala = 'ampliar' }
  return @{ area = [pscustomobject]@{ n = [int]$anc.n; paineis = @($cells.Keys | Sort-Object); w = [int]($x1 - $x0); h = [int]($y1 - $y0); escala = $Escala } }
}

# Revalida um mosaico inteiro (de cenario ou de desfazer) contra as telas atuais
function Test-Mosaic($Tiles, $Mosaic) {
  $ok = @(); $usado = @{}
  foreach ($a in @($Mosaic)) {
    $r = Resolve-MergeArea $Tiles @() ([int[]]@($a.paineis | ForEach-Object { [int]$_ })) ([string]$a.escala)
    if ($r.erro) { return @{ erro = "mosaico do painel $($a.n): $($r.erro)" } }
    foreach ($p in $r.area.paineis) {
      if ($usado.ContainsKey($p)) { return @{ erro = "painel $p em duas areas do mosaico" } }
      $usado[$p] = 1
    }
    $ok += $r.area
  }
  return @{ mosaico = $ok }
}

function Get-AreaLabel($Tiles, $a) {
  $t = $Tiles | Where-Object { $_.n -eq [int]$a.n } | Select-Object -First 1
  if (-not $t) { return '?' }
  return "$([math]::Round($a.w / $t.w))x$([math]::Round($a.h / $t.h))"
}

function Test-PanelInput($b) {
  if (-not $b.nome -or $b.nome.Length -gt 60) { return "Nome obrigatorio (ate 60 caracteres)." }
  if (-not $b.url -or $b.url.Length -gt 2048 -or $b.url -notmatch '^https?://') { return "URL invalida (precisa comecar com http:// ou https://)." }
  $z = 0.0
  if (-not [double]::TryParse([string]$b.zoom, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$z) -or $z -lt 0.25 -or $z -gt 3) {
    return "Zoom invalido (entre 0.25 e 3)."
  }
  return $null
}

# ---------------------------------------------------------------- Chrome DevTools Protocol
# Codigo compartilhado com o worker de miniaturas/status (roda em outro runspace).
$CdpCode = @'
# (no worker tambem: a auto-correcao reabre o link do painel)
# Grafana em tela cheia: acrescenta "kiosk" aos links de dashboard (/d/...) que ainda nao tem.
# Sem menu lateral nem barra de cima. Quem quiser outro modo escreve o kiosk no proprio link.
function Add-GrafanaKiosk([string]$Url) {
  if ($Url -notmatch '^https?://[^?#]*/(d|d-solo)/[^/?#]+') { return $Url }
  $frag = ''; $i = $Url.IndexOf('#'); if ($i -ge 0) { $frag = $Url.Substring($i); $Url = $Url.Substring(0, $i) }
  if ($Url -match '[?&]kiosk(=|&|$)') { return $Url + $frag }
  $sep = if ($Url.Contains('?')) { '&' } else { '?' }
  return $Url + $sep + 'kiosk' + $frag
}

function Invoke-CdpHttp([int]$N, [string]$Path) {
  $resp = $null
  try {
    $req = [Net.HttpWebRequest]::Create("http://127.0.0.1:$($BasePort + $N)$Path")
    $req.Proxy = $null; $req.Timeout = 2000; $req.ReadWriteTimeout = 2000
    $resp = $req.GetResponse()
    return (New-Object IO.StreamReader($resp.GetResponseStream())).ReadToEnd()
  } finally { if ($resp) { $resp.Close() } }
}

# Todas as paginas abertas no Chrome do painel (normalmente uma so)
function Get-CdpPages([int]$N) {
  try {
    $list = Invoke-CdpHttp $N '/json' | ConvertFrom-Json
    return @($list | ForEach-Object { $_ } | Where-Object { $_.type -in 'page', 'app' -and [string]$_.url -notmatch '^(devtools|chrome-extension):' })
  } catch { return @() }
}

function Get-CdpVisibility($Page) {
  try { return [string](Invoke-CdpCall $Page.webSocketDebuggerUrl 'Runtime.evaluate' @{ expression = 'document.visibilityState'; returnByValue = $true } 2).result.value }
  catch { return '' }
}

# A pagina que a parede MOSTRA. Com mais de uma pagina no mesmo Chrome (link que abriu outra janela ou
# aba, sessao restaurada, Chrome aberto duas vezes no mesmo perfil) a primeira da lista podia ser uma
# escondida: a miniatura, o status e as trocas de dashboard iam para ela e a tela mostrava outra coisa.
function Get-CdpTarget([int]$N) {
  $pages = @(Get-CdpPages $N)
  if ($pages.Count -le 1) { return ($pages | Select-Object -First 1) }
  foreach ($p in $pages) { if ((Get-CdpVisibility $p) -eq 'visible') { return $p } }
  return $pages[0]
}

function Invoke-CdpCall([string]$WsUrl, [string]$Method, $Params, [int]$TimeoutSec = 10) {
  $ws = New-Object Net.WebSockets.ClientWebSocket
  $ws.Options.Proxy = $null
  $ct = [Threading.CancellationToken]::None
  try {
    if (-not $ws.ConnectAsync([Uri]$WsUrl, $ct).Wait(3000)) { throw "CDP: tempo esgotado ao conectar" }
    if ($null -eq $Params) { $Params = @{} }
    $msg   = ConvertTo-Json -Compress -Depth 10 -InputObject @{ id = 1; method = $Method; params = $Params }
    $bytes = [Text.Encoding]::UTF8.GetBytes($msg)
    if (-not $ws.SendAsync([ArraySegment[byte]]::new($bytes), [Net.WebSockets.WebSocketMessageType]::Text, $true, $ct).Wait(3000)) { throw "CDP: tempo esgotado ao enviar" }
    $buf = New-Object byte[] 65536
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
      $ms = New-Object IO.MemoryStream
      do {
        $task = $ws.ReceiveAsync([ArraySegment[byte]]::new($buf), $ct)
        if (-not $task.Wait($TimeoutSec * 1000)) { throw "CDP: tempo esgotado ao receber" }
        if ($task.Result.MessageType -eq [Net.WebSockets.WebSocketMessageType]::Close) { throw "CDP: conexao fechada pelo Chrome" }
        $ms.Write($buf, 0, $task.Result.Count)
        if ($ms.Length -gt 16MB) { throw "CDP: resposta grande demais" }
      } while (-not $task.Result.EndOfMessage)
      $obj = [Text.Encoding]::UTF8.GetString($ms.ToArray()) | ConvertFrom-Json
      if ($obj.id -eq 1) {
        if ($obj.error) { throw "CDP: $($obj.error.message)" }
        return $obj.result
      }
    }
    throw "CDP: sem resposta"
  } finally { $ws.Dispose() }
}

Add-Type -AssemblyName System.Drawing

# Reduz o JPEG nativo para a miniatura (~480 px de largura)
function ConvertTo-Thumb([byte[]]$Jpeg, [int]$Width = 480) {
  $ms = New-Object IO.MemoryStream(, $Jpeg)
  $img = [Drawing.Image]::FromStream($ms)
  try {
    $h   = [int]($img.Height * $Width / $img.Width)
    $bmp = New-Object Drawing.Bitmap($Width, $h)
    $g   = [Drawing.Graphics]::FromImage($bmp)
    $g.InterpolationMode = [Drawing.Drawing2D.InterpolationMode]::HighQualityBilinear
    $g.DrawImage($img, 0, 0, $Width, $h); $g.Dispose()
    $enc = [Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object MimeType -eq 'image/jpeg'
    $ep  = New-Object Drawing.Imaging.EncoderParameters(1)
    $ep.Param[0] = New-Object Drawing.Imaging.EncoderParameter([Drawing.Imaging.Encoder]::Quality, [long]60)
    $out = New-Object IO.MemoryStream
    $bmp.Save($out, $enc, $ep); $bmp.Dispose()
    return , $out.ToArray()
  } finally { $img.Dispose(); $ms.Dispose() }
}

# Captura SEM clip/scale: com clip o Chrome aplica um override de resolucao temporario,
# redesenha a pagina e a tela PISCA na parede. A captura nativa so le o que ja esta desenhado.
function Get-PanelShot([int]$N, $Target, [int]$Width = 480) {
  $t = $Target; if (-not $t) { $t = Get-CdpTarget $N }
  if (-not $t) { return $null }
  $shot = Invoke-CdpCall $t.webSocketDebuggerUrl 'Page.captureScreenshot' @{ format = 'jpeg'; quality = 70; fromSurface = $true }
  return (ConvertTo-Thumb ([Convert]::FromBase64String($shot.data)) $Width)
}

# Quanto da miniatura esta vermelho de alerta (vermelhos do Grafana: #F2495C, #E02F44, #C4162A...), em %.
# Reduz para 80x45 e conta os pontos bem vermelhos (laranja e vermelho escuro de fundo nao contam).
function Get-RedPct([byte[]]$Jpeg) {
  $ms = New-Object IO.MemoryStream(, $Jpeg)
  $img = [Drawing.Image]::FromStream($ms)
  $bmp = New-Object Drawing.Bitmap(80, 45, [Drawing.Imaging.PixelFormat]::Format24bppRgb)
  try {
    $g = [Drawing.Graphics]::FromImage($bmp); $g.DrawImage($img, 0, 0, 80, 45); $g.Dispose()
    $bd = $bmp.LockBits((New-Object Drawing.Rectangle(0, 0, 80, 45)), [Drawing.Imaging.ImageLockMode]::ReadOnly, [Drawing.Imaging.PixelFormat]::Format24bppRgb)
    $stride = $bd.Stride
    $buf = New-Object byte[] ($stride * 45)
    [Runtime.InteropServices.Marshal]::Copy($bd.Scan0, $buf, 0, $buf.Length)
    $bmp.UnlockBits($bd)
    $red = 0
    for ($y = 0; $y -lt 45; $y++) {
      $o = $y * $stride
      for ($x = 0; $x -lt 80; $x++) {
        $i = $o + 3 * $x; [int]$b = $buf[$i]; [int]$gr = $buf[$i + 1]; [int]$r = $buf[$i + 2]     # BGR
        if ($r -ge 170 -and $gr -le 110 -and $b -le 120 -and ($r - $gr) -ge 90) { $red++ }
      }
    }
    return [math]::Round($red * 100.0 / 3600, 1)
  } finally { $bmp.Dispose(); $img.Dispose(); $ms.Dispose() }
}
'@
. ([scriptblock]::Create($CdpCode))

# ---------------------------------------------------------------- worker: status + miniaturas em cache
# O HTTP so le o cache (resposta instantanea); o worker conversa com o Chrome em segundo plano.
$Cache = [hashtable]::Synchronized(@{})
$WorkerScript = {
  [Net.WebRequest]::DefaultWebProxy = New-Object Net.WebProxy
  . ([scriptblock]::Create($CdpCode))
  $last = [datetime]::MinValue; $lastPc = [datetime]::MinValue
  function Write-WDiag([string]$Text) { try { [IO.File]::AppendAllText($DiagFile, "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $Text`r`n") } catch {} }

  # ---- manutencao automatica: estado local do worker (hashtables: alteraveis de dentro das funcoes)
  $sha = [Security.Cryptography.SHA1]::Create()
  $hash = @{}; $hashDesde = @{}; $semResp = @{}; $cond = @{}; $ultAcao = @{}; $ultTipo = @{}; $fila = @{}; $erroPg = @{}; $naoAchou = @{}; $congAcoes = @{}
  $ws = @{ lastTask = [datetime]::MinValue; lastWd = [datetime]::MinValue; wdIdx = -1; lastCert = [datetime]::MinValue; fimFila = $null }
  try { $Cache['reabertoEm'] = [string]((Get-Content $ManutStateFile -Raw | ConvertFrom-Json).reabertoEm) } catch {}
  $PageCheckJs = @'
location.protocol + "|" + ((window.grafanaBootData && (document.querySelector('[data-testid="data-testid entity-not-found"]') ||
  [].some.call(document.querySelectorAll("h1,h2,h4"), function (h) { return /^\s*(page|dashboard|p\u00e1gina)\s+(not found|n\u00e3o encontrad[ao])\s*$/i.test(h.textContent || ""); }))) ? "nao-encontrado" : "ok")
'@
  function Add-Evento([string]$Txt) {
    $t2 = Get-Date
    $Cache['eventos'] = @(@("$($t2.ToString('dd/MM HH:mm')) $Txt") + @($Cache['eventos'] | Where-Object { $_ }) | Select-Object -First 30)
    try { [IO.File]::AppendAllText($AuditFile, ("{0} | sistema | local | AUTO_CORRECAO | {1}`r`n" -f $t2.ToString('yyyy-MM-dd HH:mm:ss'), $Txt)) } catch {}
    Write-WDiag "AUTO $Txt"
  }
  function Invoke-WallTask([switch]$Forcar) {
    if ($Cache['pausa']) { return }
    if (-not $Forcar -and ((Get-Date) - $ws.lastTask).TotalSeconds -lt 60) { return }
    $ws.lastTask = Get-Date
    try { & schtasks.exe /Run /TN $WallTask 2>&1 | Out-Null } catch { Write-WDiag "AVISO tarefa ${WallTask}: $($_.Exception.Message)" }
  }
  function Stop-Profile([int]$N) {
    $rx = [regex]::Escape((Join-Path $ProfilesDir "painel$N")) + '(["\s]|$)'
    Get-CimInstance Win32_Process -Filter "Name='chrome.exe'" | Where-Object { $_.CommandLine -match $rx } |
      ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
  }

  # ---- login automatico em sites cadastrados (Conta > Logins de sites)
  # $slog[n] = @{ id; tent; ult; falhou }: no maximo 1 tentativa a cada 45 s; depois de 3 sem sair da tela
  # de login, para por 30 min (senha errada repetida pode bloquear a conta no AD).
  $slog = @{}; $naLogin = @{}; $siteDe = @{}; $loginUrlOk = @{}; $copiaEm = @{}; $copiaQtd = @{}; $siteUlt = @{}
  $SiteEntropyW = [Text.Encoding]::UTF8.GetBytes('Scry-Site-v1')
  # site cujo endereco e o comeco do link (o mais especifico ganha); $null se nenhum
  function Find-SiteFor([string]$Url, $N = -1) {
    # login so de alguns paineis (soPaineis) vale mais que o login geral do mesmo endereco
    $best = $null; $bestScore = -1
    foreach ($x in @($Cache['sites'])) {
      if (-not $x -or -not $x.base) { continue }
      $b = [string]$x.base
      if ($Url.Length -ge $b.Length -and $Url.StartsWith($b, [StringComparison]::OrdinalIgnoreCase) -and
          ($Url.Length -eq $b.Length -or '/?#'.Contains([string]$Url[$b.Length]) -or $b.EndsWith('/'))) {
        $so = @($x.soPaineis | Where-Object { "$_" -match '^\d{1,2}$' } | ForEach-Object { [int]"$_" })
        $score = $b.Length * 2
        if ($so.Count) { if ($N -lt 0 -or $so -notcontains [int]$N) { continue }; $score++ }
        if ($score -gt $bestScore) { $best = $x; $bestScore = $score }
      }
    }
    return $best
  }
  # Copia os cookies do site do painel que ja esta dentro para o que esta na tela de login e abre de novo o
  # link do painel (o Chrome de cada painel tem perfil proprio).
  function Copy-SiteSession($De, $Para, $Site, [string]$Link) {
    $urlDe = [string]$De.url
    $ck = Invoke-CdpCall $De.webSocketDebuggerUrl 'Network.getCookies' @{ urls = @($urlDe, ([string]$Site.base + '/')) } 5
    $lista = @(foreach ($c in @($ck.cookies)) {
      if (-not $c) { continue }
      $o = [ordered]@{ name = [string]$c.name; value = [string]$c.value; domain = [string]$c.domain; path = [string]$c.path
                       secure = [bool]$c.secure; httpOnly = [bool]$c.httpOnly }
      if ($c.sameSite) { $o.sameSite = [string]$c.sameSite }
      if (-not $c.session -and $c.expires -and [double]$c.expires -gt 0) { $o.expires = [double]$c.expires }
      $o
    })
    if (-not $lista.Count) { throw "o painel de origem nao tem cookies de $($Site.base)" }
    Invoke-CdpCall $Para.webSocketDebuggerUrl 'Network.setCookies' @{ cookies = $lista } 5 | Out-Null
    # link do painel; se ele for a propria tela de login/logout, abre a pagina em que o outro painel esta
    $dest = $Link
    if (-not $dest -or $dest -match '(?i)log_?in|log_?out|logon|logoff|signin|sign_in|/sair' -or -not $dest.StartsWith([string]$Site.base, [StringComparison]::OrdinalIgnoreCase)) { $dest = $urlDe }
    if ($dest -match '(?i)log_?out|logoff' -or -not $dest.StartsWith([string]$Site.base, [StringComparison]::OrdinalIgnoreCase)) { $dest = [string]$Site.base + '/' }
    Invoke-CdpCall $Para.webSocketDebuggerUrl 'Page.navigate' @{ url = $dest } 5 | Out-Null
    return $lista.Count
  }
  # Ha um campo de senha visivel? (sem enviar a senha para a pagina)
  function Test-LoginPage($T, $Site) {
    $sel = if ($Site.campoSenha) { $Site.campoSenha } else { 'input[type=password]' }
    $js = '(function(s){var l;try{l=document.querySelectorAll(s)}catch(e){return "seletor"}' +
          'for(var i=0;i<l.length;i++){if(l[i].getClientRects().length)return "login"}return "ok"})(' + (ConvertTo-Json -InputObject $sel -Compress) + ')'
    $r = Invoke-CdpCall $T.webSocketDebuggerUrl 'Runtime.evaluate' @{ expression = $js; returnByValue = $true } 5
    return [string]$r.result.value
  }
  # Preenche usuario e senha e clica no botao de entrar. A pagina so recebe a senha se ainda estiver
  # no endereco do site (confere de novo dentro da pagina, na hora).
  function Invoke-SiteLogin($T, $Site) {
    $pw = [Text.Encoding]::UTF8.GetString([Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String([string]$Site.senha), $SiteEntropyW, 'LocalMachine'))
    $c = ConvertTo-Json -Compress -InputObject ([ordered]@{ base = [string]$Site.base; u = [string]$Site.usuario; p = $pw; lembrar = [bool]$Site.lembrar
      su = [string]$Site.campoUsuario; sp = [string]$Site.campoSenha; sb = [string]$Site.botao })
    $pw = $null
    $r = Invoke-CdpCall $T.webSocketDebuggerUrl 'Runtime.evaluate' @{ expression = ($SiteLoginJs + '(' + $c + ')'); awaitPromise = $true; returnByValue = $true } 10
    return [string]$r.result.value
  }
  $SiteLoginJs = @'
(async function (c) {
  var href = location.href.toLowerCase(), base = c.base.toLowerCase();
  if (href.indexOf(base) !== 0 || (href.length > base.length && "/?#".indexOf(href.charAt(base.length)) < 0 && base.slice(-1) !== "/")) return "outro-endereco";
  var vis = function (e) { return !!e && !e.disabled && e.getClientRects().length > 0; };
  var all = function (s, root) { try { return Array.prototype.slice.call((root || document).querySelectorAll(s)); } catch (e) { return null; } };
  var pick = function (s, root) { var l = all(s, root); if (l === null) return null; return l.filter(vis)[0] || null; };
  var pw = pick(c.sp || "input[type=password]");
  if (!pw) return "sem-campo-senha";
  var form = pw.form || pw.closest("form") || document;
  var us = null;
  if (c.su) us = pick(c.su);
  else {
    var cands = (all("input:not([type]),input[type=text],input[type=email],input[type=tel]", form) || []).filter(vis);
    if (!cands.length && form !== document) cands = (all("input:not([type]),input[type=text],input[type=email],input[type=tel]") || []).filter(vis);
    for (var i = 0; i < cands.length; i++) if (cands[i].compareDocumentPosition(pw) & Node.DOCUMENT_POSITION_FOLLOWING) us = cands[i];
    if (!us) us = cands[0] || null;
  }
  if (c.su && !us) return "sem-campo-usuario";
  // valor pelo setter nativo + eventos: assim React/Angular/Vue enxergam o que foi digitado
  var setv = function (e, v) {
    e.focus();
    var d = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value"); d.set.call(e, v);
    e.dispatchEvent(new Event("input", { bubbles: true })); e.dispatchEvent(new Event("change", { bubbles: true }));
  };
  if (us) setv(us, c.u);
  setv(pw, c.p);
  if (c.lembrar) {
    // checkbox escondido atras de um botao "On/Off" tambem conta; o texto e o do rotulo ou de um bloco pequeno em volta
    var cbs = all("input[type=checkbox]", form) || [];
    if (!cbs.length && form !== document) cbs = all("input[type=checkbox]") || [];
    for (var k = 0; k < cbs.length; k++) {
      var cb = cbs[k], t = (cb.name || "") + " " + (cb.id || "");
      if (cb.labels) for (var j = 0; j < cb.labels.length; j++) t += " " + cb.labels[j].textContent;
      for (var a = cb.parentElement, h = 0; a && h < 4; a = a.parentElement, h++) { if ((a.textContent || "").length < 120) t += " " + a.textContent; }
      if (/lembr|remember|manter|keep|salvar/i.test(t) && !cb.checked) cb.click();
    }
  }
  await new Promise(function (r) { setTimeout(r, 400); });
  var bt = null;
  if (c.sb) { bt = pick(c.sb); if (!bt) return "sem-botao"; }
  if (!bt) {
    var bs = (all("button,input[type=submit],input[type=button],[role=button],a.btn", form) || []).filter(vis);
    if (!bs.length && form !== document) bs = (all("button,input[type=submit],input[type=button],[role=button]") || []).filter(vis);
    var txt = function (b) { return ((b.textContent || "") + " " + (b.value || "") + " " + (b.getAttribute("aria-label") || "")).trim(); };
    bt = bs.filter(function (b) { return /entrar|login|log in|logon|acessar|sign in|continuar|enviar/i.test(txt(b)); })[0] ||
         bs.filter(function (b) { return b.type === "submit"; })[0] || null;
  }
  if (bt) { bt.click(); return "enviado"; }
  if (pw.form) { if (pw.form.requestSubmit) pw.form.requestSubmit(); else pw.form.submit(); return "enviado"; }
  ["keydown", "keypress", "keyup"].forEach(function (ty) { pw.dispatchEvent(new KeyboardEvent(ty, { key: "Enter", code: "Enter", keyCode: 13, which: 13, bubbles: true })); });
  return "enter";
})
'@

  while ($true) {
    # Protecao de memoria nesta thread (independe da thread HTTP, que pode estar presa)
    $mb = [math]::Round([Diagnostics.Process]::GetCurrentProcess().PrivateMemorySize64 / 1MB)
    $r = $Cache['_req']
    if ($r -and -not $r.logado -and ((Get-Date) - $r.t).TotalSeconds -gt 10) {
      Write-WDiag "PRESO ha >10s: $($r.p) mem=${mb}MB"; $r.logado = $true
    }
    if ($mb -gt $MaxMemMB) {
      Write-WDiag "REINICIO_MEMORIA (worker) ${mb}MB > ${MaxMemMB}MB; requisicao em curso: $(if ($r) { $r.p } else { '-' })"
      [Environment]::Exit(1)
    }
    try {
      $now  = Get-Date

      # pausa com prazo vencido: religa a parede sozinho
      $pz = $Cache['pausa']
      if ($pz -and $pz.ate -and ([datetime]$pz.ate) -le $now) {
        Remove-Item -LiteralPath $PauseFile -Force -ErrorAction SilentlyContinue
        $Cache['pausa'] = $null
        try { [IO.File]::AppendAllText($AuditFile, ("{0} | sistema | local | PAREDE_RELIGADA | prazo da pausa venceu`r`n" -f $now.ToString('yyyy-MM-dd HH:mm:ss'))) } catch {}
        try { & schtasks.exe /Run /TN $WallTask 2>&1 | Out-Null } catch { Write-WDiag "AVISO tarefa ${WallTask}: $($_.Exception.Message)" }
        foreach ($k in 0..($PanelCount - 1)) { $Cache["pedido$k"] = $now.AddSeconds(25) }
      }

      # paineis mesclados a outro (janela fechada de proposito): sem status, sem miniatura, sem pedidos
      $abs = $Cache['absorvidos']; if (-not $abs) { $abs = @{} }
      $thumbW = $Cache['thumbW']; if (-not $thumbW) { $thumbW = @{} }
      foreach ($n in @($abs.Keys)) {
        $Cache["st$n"] = [pscustomobject]@{ n = $n; online = $false; urlAtual = $null; absorvido = $abs[$n] }
        foreach ($k in "img$n", "imgT$n", "pedido$n", "recarregar$n") { $Cache.Remove($k) }
      }
      # paineis vazios (sem dashboard): mesmo tratamento - daqui para baixo $abs pula os dois
      $vz = $Cache['vazios']
      if ($vz -and $vz.Count) {
        $abs = $abs.Clone()
        foreach ($n in @($vz.Keys)) {
          if ($abs.ContainsKey($n)) { continue }
          $Cache["st$n"] = [pscustomobject]@{ n = $n; online = $false; urlAtual = $null; vazio = $true }
          foreach ($k in "img$n", "imgT$n", "pedido$n", "recarregar$n", "al$n") { $Cache.Remove($k) }
          $abs[$n] = -1
        }
      }

      # recarregamentos agendados (Recarregar tudo = um painel a cada 1,5 s)
      foreach ($n in 0..($PanelCount - 1)) {
        $rd = $Cache["recarregar$n"]
        if ($rd -and $rd -le $now) {
          $Cache.Remove("recarregar$n")
          try {
            $t = Get-CdpTarget $n
            if ($t) { Invoke-CdpCall $t.webSocketDebuggerUrl 'Page.reload' @{ ignoreCache = $true } | Out-Null; $Cache["pedido$n"] = $now.AddSeconds(4) }
          } catch {}
        }
      }

      # status do PC (a cada 15 s)
      if (($now - $lastPc).TotalSeconds -ge 15) {
        $lastPc = $now
        try {
          $os  = Get-CimInstance Win32_OperatingSystem
          $cpu = (Get-CimInstance Win32_Processor | Measure-Object LoadPercentage -Average).Average
          $ch  = @(Get-CimInstance Win32_Process -Filter "Name='chrome.exe'" | Where-Object { $_.CommandLine -like "*$ProfilesDir*" })
          $Cache['pc'] = [pscustomobject]@{
            memTotalMB = [math]::Round($os.TotalVisibleMemorySize / 1KB)
            memLivreMB = [math]::Round($os.FreePhysicalMemory / 1KB)
            cpu        = [int]$cpu
            uptimeH    = [math]::Round(($now - $os.LastBootUpTime).TotalHours, 1)
            chromeMB   = [math]::Round((($ch | Measure-Object PrivatePageCount -Sum).Sum) / 1MB)
            chromeProc = $ch.Count
            managerMB  = $mb
            t          = $now.ToString('s')
          }
        } catch {}
      }

      $man = $Cache['manut']; if (-not $man) { $man = @{ auto = $true; congeladoMin = 15; reabrirHora = '04:00' } }
      $pausada = [bool]$Cache['pausa']

      # certificado em uso na porta principal (a cada 30 min) - para o /api/saude e o Zabbix
      if (($now - $ws.lastCert).TotalMinutes -ge 30) {
        $ws.lastCert = $now
        try {
          $txt = (& netsh.exe http show sslcert 2>&1 | Out-String) -split '(\r?\n){2,}'
          $bloco = $txt | Where-Object { $_ -match ":$MainPort\b" -and $_ -match '\b[0-9a-fA-F]{40}\b' } | Select-Object -First 1
          if ($bloco -and $bloco -match '\b([0-9a-fA-F]{40})\b') {
            $c = Get-Item "Cert:\LocalMachine\My\$($Matches[1])" -ErrorAction Stop
            $Cache['cert'] = [pscustomobject]@{ dias = [int][math]::Floor(($c.NotAfter - $now).TotalDays); vence = $c.NotAfter.ToString('yyyy-MM-dd'); assunto = ($c.Subject -replace ',.*$', '') }
          }
        } catch {}
      }

      # vigia: a cada 6 s tira um print de um painel (rodizio) mesmo sem ninguem olhando - detecta
      # janela que nao responde e imagem congelada (cada painel e conferido ~1 vez por minuto)
      $wd = -1
      if (($now - $ws.lastWd).TotalSeconds -ge 6 -and -not $pausada) {
        $ws.lastWd = $now
        for ($k = 0; $k -lt $PanelCount; $k++) {
          $ws.wdIdx = ($ws.wdIdx + 1) % $PanelCount
          if (-not $abs.ContainsKey($ws.wdIdx)) { $wd = $ws.wdIdx; break }
        }
      }

      $full = ($now - $last).TotalSeconds -ge 10
      $viewed = $Cache['_visto'] -and ($Cache['_visto'] -gt $now.AddMinutes(-2))   # miniatura a cada 10 s so se alguem esta olhando
      foreach ($n in 0..($PanelCount - 1)) {
        if ($abs.ContainsKey($n)) { continue }
        $due = $Cache["pedido$n"]
        $pedido = $due -and ($due -le $now)
        if (-not $full -and -not $pedido -and $n -ne $wd) { continue }
        if ($pedido) { $Cache.Remove("pedido$n") }
        $t = Get-CdpTarget $n
        $Cache["st$n"] = [pscustomobject]@{ n = $n; online = [bool]$t; urlAtual = $(if ($t) { [string]$t.url } else { $null }) }
        if ($t -and ($viewed -or $pedido -or $n -eq $wd)) {
          try {
            $w = 480; if ($thumbW.ContainsKey($n)) { $w = [int]$thumbW[$n] }
            $img = Get-PanelShot $n $t $w
            if ($img) {
              $Cache["img$n"] = $img; $Cache["imgT$n"] = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
              # rodizio que segura o cenario em alerta: mede o vermelho de cada miniatura nova
              if ($Cache['rotRed']) { try { $Cache["red$n"] = [pscustomobject]@{ pct = (Get-RedPct $img); t = $now } } catch {} }
              $semResp[$n] = 0
              $h = [BitConverter]::ToString($sha.ComputeHash($img))
              if ($hash[$n] -ne $h) {
                if ($hash[$n]) { $congAcoes[$n] = 0 }       # so zera quando a imagem MUDOU (nao na 1a imagem apos reabrir)
                $hash[$n] = $h; $hashDesde[$n] = $now
              }
            }
            if ($n -eq $wd) {
              # paginas a mais no mesmo Chrome, escondidas atras da que esta na parede: fecha (so gastam
              # memoria e confundem o painel). So quando a da parede esta mesmo visivel.
              $extras = @(Get-CdpPages $n | Where-Object { $_.id -ne $t.id })
              if ($extras.Count -and (Get-CdpVisibility $t) -eq 'visible') {
                foreach ($x in $extras) {
                  if ((Get-CdpVisibility $x) -eq 'visible') { continue }
                  try { Invoke-CdpHttp $n "/json/close/$($x.id)" | Out-Null; Add-Evento "painel ${n}: fechada pagina escondida ($([string]$x.url))" } catch {}
                }
              }
              # pagina de erro do Chrome (sem rede/DNS): a lista de abas mantem o endereco original, so a pagina sabe
              # e a tela "Dashboard/Page not found" do Grafana (o endereco parece certo, a pagina nao)
              $pr = Invoke-CdpCall $t.webSocketDebuggerUrl 'Runtime.evaluate' @{ expression = $PageCheckJs; returnByValue = $true } 5
              $pv = [string]$pr.result.value
              $erroPg[$n] = $pv.StartsWith('chrome-error:')
              $naoAchou[$n] = $pv.EndsWith('|nao-encontrado')
            }
          } catch { if ($n -eq $wd) { $semResp[$n] = [int]$semResp[$n] + 1 } }
        } elseif (-not $t) { $Cache.Remove("img$n"); $Cache.Remove("imgT$n"); $semResp[$n] = 0; $hash.Remove($n); $erroPg.Remove($n); $naoAchou.Remove($n) }
      }

      # ---- login automatico em sites cadastrados (a cada 10 s, so nos paineis de um site com login)
      # Cada painel e um Chrome com perfil proprio (cookies separados). Varios paineis do mesmo site com o
      # mesmo usuario fariam um login cada, e site que aceita uma sessao por usuario (BOSS) derruba as
      # outras: loga e desloga sem parar. Por isso: 1) painel na tela de login primeiro recebe a sessao
      # (cookies) de outro painel do mesmo site que ja esta dentro; 2) so um login de verdade por site a
      # cada 45 s; os outros paineis esperam e copiam a sessao dele.
      if ($full) {
        $rs = $Cache['slogReset']
        if ($rs) { $Cache.Remove('slogReset'); foreach ($k in @($slog.Keys)) { if ($slog[$k].id -eq $rs) { $slog.Remove($k) } }; foreach ($k in @($siteUlt.Keys)) { if ($k -eq $rs) { $siteUlt.Remove($k) } } }
        # 1a passada: em que site cada painel esta e se mostra a tela de login
        $det = @{}
        foreach ($n in 0..($PanelCount - 1)) {
          $s = $Cache["st$n"]
          $site = $null
          if (-not $abs.ContainsKey($n) -and -not $pausada -and $s -and $s.online -and $s.urlAtual) { $site = Find-SiteFor ([string]$s.urlAtual) $n }
          if (-not $site) {
            $slog.Remove($n); $naLogin.Remove($n); $siteDe.Remove($n); $Cache.Remove("slog$n"); $loginUrlOk.Remove($n); $copiaEm.Remove($n); $copiaQtd.Remove($n)
            # link com /login no endereco (ex.: .../servlet/login) que ja entrou: sem campo de senha visivel nao e tela de login
            if ($s -and $s.online -and [string]$s.urlAtual -match '^https?://[^?#]+/login([?#/]|$)' -and -not $abs.ContainsKey($n) -and -not $pausada) {
              try { $t = Get-CdpTarget $n; if ($t -and (Test-LoginPage $t @{ campoSenha = $null }) -eq 'ok') { $loginUrlOk[$n] = $true } } catch {}
            }
            continue
          }
          $loginUrlOk.Remove($n)
          $siteDe[$n] = $site.id
          try {
            $t = Get-CdpTarget $n; if (-not $t) { continue }
            $det[$n] = @{ site = $site; t = $t; res = (Test-LoginPage $t $site) }
          } catch {
            $Cache["slog$n"] = [pscustomobject]@{ id = $site.id; estado = 'erro'; desde = $now.ToString('s'); msg = $_.Exception.Message }
          }
        }
        # 2a passada: paineis dentro do site ficam como estao; os da tela de login copiam a sessao ou entram
        foreach ($n in @($det.Keys | Sort-Object)) {
          $d = $det[$n]; $site = $d.site; $t = $d.t; $res = $d.res
          try {
            if ($res -ne 'login') {
              $naLogin.Remove($n); $copiaEm.Remove($n); $copiaQtd.Remove($n)
              if ($slog.ContainsKey($n) -and $slog[$n].tent -gt 0 -and $res -eq 'ok') { Add-Evento "painel ${n}: login em $($site.nome) feito" }
              $slog.Remove($n)
              if ($res -eq 'seletor') { $Cache["slog$n"] = [pscustomobject]@{ id = $site.id; estado = 'seletor'; desde = $now.ToString('s'); msg = 'seletor do campo de senha invalido' } }
              else { $Cache.Remove("slog$n") }
              continue
            }
            $naLogin[$n] = $true
            if (-not $slog.ContainsKey($n) -or $slog[$n].id -ne $site.id) { $slog[$n] = @{ id = $site.id; tent = 0; ult = $null; falhou = $null; desde = $now; msg = '' } }
            $L = $slog[$n]

            # outro painel do mesmo site ja esta dentro: usa a mesma sessao (1 copia por minuto, no maximo 2
            # seguidas; se nao adiantar, faz o login normal)
            $doador = @($det.Keys | Where-Object { $_ -ne $n -and $det[$_].site.id -eq $site.id -and $det[$_].res -eq 'ok' } | Sort-Object) | Select-Object -First 1
            if ([int]$copiaQtd[$n] -ge 2) { $doador = $null }
            if ($null -ne $doador -and (-not $copiaEm.ContainsKey($n) -or ($now - $copiaEm[$n]).TotalSeconds -ge 60)) {
              $copiaEm[$n] = $now; $copiaQtd[$n] = [int]$copiaQtd[$n] + 1
              $lk = ''; if ($Cache['urls']) { $lk = [string]$Cache['urls'][$n] }
              $qtd = Copy-SiteSession $det[$doador].t $t $site $lk
              $Cache["slog$n"] = [pscustomobject]@{ id = $site.id; estado = 'entrando'; desde = $L.desde.ToString('s'); msg = "sessao copiada do painel $doador" }
              Add-Evento "painel ${n}: tela de login de $($site.nome); usando a sessao do painel $doador ($qtd cookies), sem novo login"
              $Cache["pedido$n"] = $now.AddSeconds(5)
              continue
            }
            if ($null -ne $doador -and ($now - $copiaEm[$n]).TotalSeconds -lt 60) { continue }   # acabou de copiar: espera a pagina

            if ($L.falhou) {
              if (($now - $L.falhou).TotalMinutes -lt 30) { continue }
              $L.falhou = $null; $L.tent = 0
            }
            if ($L.ult -and ($now - $L.ult).TotalSeconds -lt 45) { continue }
            # um login de verdade por site de cada vez: os outros paineis esperam e depois copiam a sessao
            if ($siteUlt.ContainsKey($site.id) -and ($now - $siteUlt[$site.id]).TotalSeconds -lt 45) {
              $Cache["slog$n"] = [pscustomobject]@{ id = $site.id; estado = 'entrando'; desde = $L.desde.ToString('s'); msg = 'esperando o login de outro painel deste site' }
              continue
            }
            if ($L.tent -ge 3) {
              $L.falhou = $now
              $Cache["slog$n"] = [pscustomobject]@{ id = $site.id; estado = 'recusado'; desde = $L.desde.ToString('s'); msg = "3 tentativas sem sair da tela de login ($($L.msg)); nova tentativa em 30 min" }
              Add-Evento "painel ${n}: login automatico em $($site.nome) nao entrou depois de 3 tentativas; tenta de novo em 30 min (confira usuario e senha em Conta > Logins de sites)"
              continue
            }
            $L.tent++; $L.ult = $now; $siteUlt[$site.id] = $now
            $r = Invoke-SiteLogin $t $site
            $L.msg = $r
            $Cache["slog$n"] = [pscustomobject]@{ id = $site.id; estado = 'entrando'; desde = $L.desde.ToString('s'); msg = "tentativa $($L.tent): $r" }
            Add-Evento "painel ${n}: tela de login de $($site.nome), login automatico (tentativa $($L.tent): $r)"
            $Cache["pedido$n"] = $now.AddSeconds(5)
          } catch {
            $Cache["slog$n"] = [pscustomobject]@{ id = $site.id; estado = 'erro'; desde = $now.ToString('s'); msg = $_.Exception.Message }
          }
        }
      }

      # ---- avaliacao e auto-correcao (a cada 10 s)
      if ($full) {
        foreach ($n in 0..($PanelCount - 1)) {
          if ($abs.ContainsKey($n) -or $pausada -or $fila.ContainsKey($n)) { $Cache.Remove("al$n"); $cond.Remove($n); continue }
          $s = $Cache["st$n"]; $url = if ($s) { [string]$s.urlAtual } else { '' }
          $ocupado = [bool]($Cache["pedido$n"] -or $Cache["recarregar$n"])
          # condicao bruta (a mais grave primeiro)
          $c = $null
          if (-not $s -or -not $s.online) { $c = 'offline' }
          elseif ([int]$semResp[$n] -ge 3) { $c = 'naoResponde' }
          elseif ($url -like 'chrome-error:*' -or $erroPg[$n]) { $c = 'erro' }
          elseif ($naoAchou[$n]) { $c = 'naoEncontrado' }
          # site com login cadastrado: vale o que a pagina mostra (campo de senha), nao o endereco
          elseif ($naLogin[$n] -or (-not $siteDe.ContainsKey($n) -and -not $loginUrlOk[$n] -and $url -match '^https?://[^?#]+/login([?#/]|$)')) { $c = 'login' }
          elseif ($man.congeladoMin -gt 0 -and $url -match '[?&]refresh=' -and $hashDesde[$n] -and ($now - $hashDesde[$n]).TotalMinutes -ge $man.congeladoMin) { $c = 'travado' }
          if (-not $c) { $Cache.Remove("al$n"); $cond.Remove($n); continue }
          if (-not $cond[$n] -or $cond[$n].c -ne $c) { $cond[$n] = @{ c = $c; t = $now } }
          $dur = ($now - $cond[$n].t).TotalSeconds
          $limite = @{ offline = 120; naoResponde = 0; erro = 60; login = 120; travado = 0; naoEncontrado = 20 }[$c]
          if ($dur -lt $limite) { $Cache.Remove("al$n"); continue }
          $desde = if ($c -eq 'travado') { $hashDesde[$n] } else { $cond[$n].t }
          $Cache["al$n"] = [pscustomobject]@{ estado = $c; desde = $desde.ToString('s') }

          # acao automatica (no maximo 1 a cada 5 min por painel; nunca no meio de uma acao do usuario)
          if (-not $man.auto -or $ocupado) { continue }
          if ($c -eq 'login' -and $siteDe.ContainsKey($n)) { continue }     # site cadastrado: o login automatico acima cuida
          if ($ultAcao[$n] -and ($now - $ultAcao[$n]).TotalMinutes -lt 5) { continue }
          # congelado: no maximo recarregar e depois reabrir; se continuar igual, so alerta (pode ser estatico de verdade)
          if ($c -eq 'travado' -and [int]$congAcoes[$n] -ge 2) { continue }
          if ($c -eq 'travado') { $congAcoes[$n] = [int]$congAcoes[$n] + 1 }
          $acao = $null
          try {
            switch ($c) {
              'offline'     { Invoke-WallTask; $acao = "painel $n fechado ha 2 min: watchdog acionado" }
              'naoResponde' { Stop-Profile $n; Start-Sleep -Milliseconds 1500; Invoke-WallTask -Forcar; $semResp[$n] = 0; $acao = "painel $n nao respondia: janela reaberta" }
              'erro'        { $t = Get-CdpTarget $n; if ($t) { Invoke-CdpCall $t.webSocketDebuggerUrl 'Page.reload' @{ ignoreCache = $true } | Out-Null }; $acao = "painel $n com erro de rede: recarregado" }
              'login'       { Invoke-WallTask -Forcar; $acao = "painel $n na tela de login do Grafana: login automatico refeito" }
              'naoEncontrado' {
                # o link do painel ja vem com o orgId certo (o gerenciador grava): abre de novo
                $lk = ''; if ($Cache['urls']) { $lk = [string]$Cache['urls'][$n] }
                $t = Get-CdpTarget $n
                if ($t -and $lk) { Invoke-CdpCall $t.webSocketDebuggerUrl 'Page.navigate' @{ url = (Add-GrafanaKiosk $lk) } 5 | Out-Null }
                $naoAchou.Remove($n)
                $acao = "painel $n mostrava 'nao encontrado' do Grafana (aberto: $url): link do painel aberto de novo"
              }
              'travado'     {
                if ([int]$congAcoes[$n] -ge 2) {
                  Stop-Profile $n; Start-Sleep -Milliseconds 1500; Invoke-WallTask -Forcar; $ultTipo[$n] = 'reabrir'
                  $acao = "painel $n continuou congelado depois de recarregar: janela reaberta"
                } else {
                  $t = Get-CdpTarget $n; if ($t) { Invoke-CdpCall $t.webSocketDebuggerUrl 'Page.reload' @{ ignoreCache = $true } | Out-Null }
                  $ultTipo[$n] = 'recarregar'; $acao = "painel $n com imagem congelada ha $($man.congeladoMin) min: recarregado"
                }
                $hashDesde[$n] = $now
              }
            }
          } catch { $acao = "painel ${n}: falha ao corrigir ($c): $($_.Exception.Message)" }
          if ($acao) {
            $ultAcao[$n] = $now; if ($c -ne 'travado') { $ultTipo[$n] = $c }
            $Cache["pedido$n"] = $now.AddSeconds(15)
            Add-Evento $acao
          }
        }
      }

      # ---- reabertura diaria preventiva (libera a memoria que o Chrome acumula em dias ligado)
      if (-not $pausada -and [string]$man.reabrirHora -match '^([01]\d|2[0-3]):([0-5]\d)$') {
        $alvo = $now.Date.AddHours([int]$Matches[1]).AddMinutes([int]$Matches[2])
        $hoje = $now.ToString('yyyy-MM-dd')
        if ($now -ge $alvo -and $now -lt $alvo.AddMinutes(30) -and $Cache['reabertoEm'] -ne $hoje) {
          $Cache['reabertoEm'] = $hoje
          try { [IO.File]::WriteAllText($ManutStateFile, (@{ reabertoEm = $hoje } | ConvertTo-Json)) } catch {}
          $vis = @(0..($PanelCount - 1) | Where-Object { -not $abs.ContainsKey($_) })
          for ($i = 0; $i -lt $vis.Count; $i++) { $fila[$vis[$i]] = $now.AddSeconds(40 * $i) }
          $ws.fimFila = $now.AddSeconds(40 * $vis.Count)
          $gb = if ($Cache['pc']) { '{0:N1} GB' -f ($Cache['pc'].chromeMB / 1024) } else { '?' }
          Add-Evento "reabertura diaria: $($vis.Count) janelas, uma a cada 40 s (Chrome antes: $gb)"
        }
      }
      foreach ($n in @($fila.Keys)) {
        if ($pausada) { $fila.Clear(); break }
        if ($fila[$n] -le $now) {
          $fila.Remove($n)
          Stop-Profile $n; Start-Sleep -Milliseconds 1500; Invoke-WallTask -Forcar
          $Cache["pedido$n"] = $now.AddSeconds(15); $cond.Remove($n)
        }
      }
      if ($ws.fimFila -and $now -ge $ws.fimFila -and -not $fila.Count) {
        $ws.fimFila = $null; Invoke-WallTask -Forcar      # garante que nenhuma ficou fechada
        $gb = if ($Cache['pc']) { '{0:N1} GB' -f ($Cache['pc'].chromeMB / 1024) } else { '?' }
        Add-Evento "reabertura diaria concluida (Chrome agora: $gb)"
      }

      if ($full) { $last = $now; $Cache['_ciclo'] = $now }
    } catch {
      $em = "$($_.Exception.Message) (linha $($_.InvocationInfo.ScriptLineNumber))"
      if ($Cache['_erroWorkerMsg'] -ne $em) { Write-WDiag "ERRO worker: $em"; $Cache['_erroWorkerMsg'] = $em }   # registra cada erro novo uma vez
      $Cache['_erroWorker'] = "$(Get-Date -Format s) $em"
    }
    Start-Sleep -Milliseconds 500
  }
}

function Start-Worker {
  $rs = [runspacefactory]::CreateRunspace(); $rs.Open()
  foreach ($v in 'Cache', 'CdpCode', 'BasePort', 'PanelCount', 'MaxMemMB', 'DiagFile', 'PauseFile', 'AuditFile', 'WallTask', 'ProfilesDir', 'MainPort', 'ManutStateFile') { $rs.SessionStateProxy.SetVariable($v, (Get-Variable $v -ValueOnly)) }
  $ps = [powershell]::Create(); $ps.Runspace = $rs
  $ps.AddScript($WorkerScript) | Out-Null
  $script:WorkerHandle = $ps.BeginInvoke()
  $script:WorkerPs = $ps
}

# Pede uma miniatura nova do painel daqui a $Seg segundos (tempo da pagina carregar)
function Request-Shot([int]$N, [int]$Seg = 3) { $Cache["pedido$N"] = (Get-Date).AddSeconds($Seg) }

# ---------------------------------------------------------------- Grafana: organizacao de cada dashboard
# Todos os paineis entram no Grafana com o MESMO usuario, e o Grafana guarda UMA organizacao ativa por
# usuario: abrir um link com orgId=2 troca a organizacao ativa dele (para todos os paineis). Um link SEM
# orgId abre na organizacao ativa do momento; se outro painel (ou o rodizio) acabou de trocar, o dashboard
# "nao existe" ali e o Grafana mostra "Dashboard not found" - e reabrir nao resolve. Por isso o Scry
# descobre a organizacao de cada dashboard e grava o orgId no link (paineis, cenarios e biblioteca).
# A consulta roda dentro de um painel ja aberto naquele Grafana (mesma sessao, nada de senha) com o
# cabecalho X-Grafana-Org-Id, que NAO muda a organizacao ativa.
$GrafanaOrgs = @{}            # "origem+subpasta|uid" -> orgId (-1 = Grafana com uma organizacao so: nao precisa)
$GrafanaOrgTry = @{}          # "origem+subpasta|uid" -> ultima tentativa (nao achou: tenta de novo em 10 min)
$GrafanaOrgCheck = [datetime]::MinValue

# Link de dashboard do Grafana SEM orgId -> @{ base; uid; chave }; $null nos outros
function Get-GrafanaDashRef([string]$Url) {
  if ($Url -notmatch '^(https?://[^/?#]+)((?:/[^?#]*)?)/(?:d|d-solo)/([^/?#]+)') { return $null }
  $base = $Matches[1].ToLower() + $Matches[2]; $uid = [Uri]::UnescapeDataString($Matches[3])
  $q = $Url.Split('#')[0]
  if ($q -match '[?&]orgId=') { return $null }
  return @{ base = $base; uid = $uid; chave = "$base|$uid" }
}

# Poe o orgId (ja descoberto) no link; sem orgId conhecido, devolve o link como esta
function Add-GrafanaOrgId([string]$Url) {
  $r = Get-GrafanaDashRef $Url
  if (-not $r) { return $Url }
  $org = [int]$GrafanaOrgs[$r.chave]
  if ($org -le 0) { return $Url }
  $frag = ''; $i = $Url.IndexOf('#'); if ($i -ge 0) { $frag = $Url.Substring($i); $Url = $Url.Substring(0, $i) }
  $q = $Url.IndexOf('?')
  if ($q -lt 0) { return $Url + '?orgId=' + $org + $frag }
  $resto = $Url.Substring($q + 1)
  if (-not $resto) { return $Url + 'orgId=' + $org + $frag }
  return $Url.Substring(0, $q + 1) + 'orgId=' + $org + '&' + $resto + $frag
}

# Grava o orgId conhecido em todos os links da configuracao. Devolve os paineis da parede que mudaram.
function Repair-GrafanaOrgIds($c) {
  $mud = @(); $outros = 0
  foreach ($p in @($c.paineis)) {
    if (-not $p -or -not $p.url) { continue }
    $nu = Add-GrafanaOrgId ([string]$p.url); if ($nu -ne [string]$p.url) { $p.url = $nu; $mud += [int]$p.n }
  }
  foreach ($cen in @($c.cenarios)) {
    foreach ($p in @($cen.paineis)) {
      if (-not $p -or -not $p.url) { continue }
      $nu = Add-GrafanaOrgId ([string]$p.url); if ($nu -ne [string]$p.url) { $p.url = $nu; $outros++ }
    }
  }
  foreach ($b in @($c.biblioteca)) {
    if (-not $b -or -not $b.url) { continue }
    $nu = Add-GrafanaOrgId ([string]$b.url); if ($nu -ne [string]$b.url) { $b.url = $nu; $outros++ }
  }
  return @{ paineis = $mud; total = $mud.Count + $outros }
}

$GrafanaOrgJs = @'
(async function (uids) {
  var b = window.grafanaBootData;
  if (!b || !b.settings) return JSON.stringify({ grafana: false });
  var sub = b.settings.appSubUrl || "";
  var r = await fetch(sub + "/api/user/orgs", { credentials: "same-origin" });
  if (!r.ok) return JSON.stringify({ grafana: true, erro: "orgs HTTP " + r.status });
  var orgs = await r.json(), map = {};
  for (var i = 0; i < uids.length; i++) {
    map[uids[i]] = 0;
    if (orgs.length < 2) { map[uids[i]] = -1; continue; }
    for (var j = 0; j < orgs.length; j++) {
      var d = await fetch(sub + "/api/dashboards/uid/" + encodeURIComponent(uids[i]),
        { credentials: "same-origin", headers: { "X-Grafana-Org-Id": String(orgs[j].orgId) } });
      if (d.ok) { map[uids[i]] = orgs[j].orgId; break; }
    }
  }
  return JSON.stringify({ grafana: true, sub: sub, map: map });
})
'@

# No laco principal (a cada 30 s): descobre a organizacao dos links novos, grava o orgId e reabre o
# link nos paineis da parede que mudaram.
function Invoke-GrafanaOrgTick {
  if (((Get-Date) - $script:GrafanaOrgCheck).TotalSeconds -lt 30) { return }
  $script:GrafanaOrgCheck = Get-Date
  if ($script:SetupPending -or (Get-Pause)) { return }
  $cfg = Get-Config
  $pend = @{}
  foreach ($x in @(@($cfg.paineis) + @($cfg.cenarios | ForEach-Object { $_.paineis }) + @($cfg.biblioteca))) {
    if (-not $x -or -not $x.url) { continue }
    $r = Get-GrafanaDashRef ([string]$x.url)
    if (-not $r -or $GrafanaOrgs.ContainsKey($r.chave)) { continue }
    if ($GrafanaOrgTry[$r.chave] -and ((Get-Date) - $GrafanaOrgTry[$r.chave]).TotalMinutes -lt 10) { continue }
    if (-not $pend[$r.base]) { $pend[$r.base] = @{} }
    $pend[$r.base][$r.uid] = $r.chave
  }
  foreach ($base in @($pend.Keys)) {
    # um painel aberto neste Grafana (endereco visto pelo worker)
    $t = $null
    for ($n = 0; $n -lt $PanelCount -and -not $t; $n++) {
      $st = $Cache["st$n"]
      if ($st -and $st.online -and ([string]$st.urlAtual).StartsWith("$base/", [StringComparison]::OrdinalIgnoreCase)) { $t = Get-CdpTarget $n }
    }
    if (-not $t) { continue }        # nenhum painel neste Grafana agora: tenta no proximo ciclo
    $uids = @($pend[$base].Keys)
    foreach ($u in $uids) { $GrafanaOrgTry[$pend[$base][$u]] = Get-Date }
    try {
      $js = $GrafanaOrgJs + '(' + (ConvertTo-Json -InputObject @($uids) -Compress) + ')'
      $res = Invoke-CdpCall $t.webSocketDebuggerUrl 'Runtime.evaluate' @{ expression = $js; awaitPromise = $true; returnByValue = $true } 20
      $o = [string]$res.result.value | ConvertFrom-Json
    } catch { Write-Diag "GRAFANA_ORG $base falhou: $($_.Exception.Message)"; continue }
    if (-not $o -or -not $o.grafana) { continue }
    if ($o.erro) { Write-Diag "GRAFANA_ORG $base falhou: $($o.erro)"; continue }
    foreach ($u in $uids) {
      $pr = $o.map.PSObject.Properties[$u]
      $org = if ($pr) { [int]$pr.Value } else { 0 }
      if ($org -ne 0) { $GrafanaOrgs[$pend[$base][$u]] = $org }
      Write-Diag "GRAFANA_ORG $base uid=$u org=$(if ($org -gt 0) { $org } elseif ($org -lt 0) { 'unica' } else { 'nao achada' })"
    }
  }
  $rep = Repair-GrafanaOrgIds $cfg
  if (-not $rep.total) { return }
  Save-Config $cfg
  Write-Audit 'sistema' 'local' 'GRAFANA_ORGID' "orgId gravado em $($rep.total) link(s); paineis reabertos no link novo: $($rep.paineis -join ',')"
  $abs = $Cache['absorvidos']; if (-not $abs) { $abs = @{} }
  foreach ($n in $rep.paineis) {
    if ($n -ge $PanelCount -or $abs.ContainsKey($n)) { continue }
    $p = $cfg.paineis | Where-Object { [int]$_.n -eq $n } | Select-Object -First 1
    try { if (Invoke-PanelNavigate $n ([string]$p.url)) { Request-Shot $n 5 } } catch {}
  }
}
function Invoke-GrafanaOrgSafe {
  try { Invoke-GrafanaOrgTick } catch { Write-Diag "GRAFANA_ORG erro: $($_.Exception.Message) (linha $($_.InvocationInfo.ScriptLineNumber))" }
}

# Pre-carga do rodizio: painel -> link que o Chrome ja esta montando escondido (speculation rules)
$Prerender = @{}

function Invoke-PanelNavigate([int]$N, [string]$Url) {
  $t = Get-CdpTarget $N
  if (-not $t) { return $false }
  $dest = Add-GrafanaKiosk (Add-GrafanaOrgId $Url)
  $pre = $script:Prerender[$N]; $script:Prerender.Remove($N)
  if ($pre -and $pre -eq $dest) {
    # a pagina pre-carregada so e aproveitada numa navegacao feita pela propria pagina (e sem o
    # DevTools conectado na hora): por isso o location.href vai num setTimeout, depois de desconectar
    try {
      $js = 'setTimeout(function(){location.href=' + (ConvertTo-Json -InputObject $dest -Compress) + '},50);1'
      Invoke-CdpCall $t.webSocketDebuggerUrl 'Runtime.evaluate' @{ expression = $js; returnByValue = $true } 5 | Out-Null
      return $true
    } catch {}
  }
  Invoke-CdpCall $t.webSocketDebuggerUrl 'Page.navigate' @{ url = $dest } | Out-Null
  return $true
}

# Pede ao Chrome do painel para montar o proximo link escondido (prerender). Na hora da troca a
# pagina pronta so aparece, sem tela de carregando. So funciona no mesmo endereco (mesmo Grafana);
# se o Chrome nao puder (memoria, outro site), a troca vira uma navegacao normal.
function Invoke-PanelPrerender([int]$N, [string]$Dest) {
  $t = Get-CdpTarget $N
  if (-not $t) { return $false }
  try { if (([Uri][string]$t.url).GetLeftPart('Authority') -ne ([Uri]$Dest).GetLeftPart('Authority')) { return $false } } catch { return $false }
  $js = "(function(u){setTimeout(function(){try{var o=document.getElementById('scry-pre');if(o)o.remove();" +
        "var s=document.createElement('script');s.type='speculationrules';s.id='scry-pre';" +
        "s.textContent=JSON.stringify({prerender:[{source:'list',urls:[u],eagerness:'immediate'}]});" +
        "(document.head||document.documentElement).appendChild(s)}catch(e){}},300);" +
        "return !!(window.HTMLScriptElement&&HTMLScriptElement.supports&&HTMLScriptElement.supports('speculationrules'))})(" +
        (ConvertTo-Json -InputObject $Dest -Compress) + ")"
  $r = Invoke-CdpCall $t.webSocketDebuggerUrl 'Runtime.evaluate' @{ expression = $js; returnByValue = $true } 5
  if ($r -and $r.result -and $r.result.value -eq $true) { $script:Prerender[$N] = $Dest; return $true }
  return $false
}

function Invoke-PanelReload([int]$N) {
  $t = Get-CdpTarget $N
  if (-not $t) { return $false }
  Invoke-CdpCall $t.webSocketDebuggerUrl 'Page.reload' @{ ignoreCache = $true } | Out-Null
  Request-Shot $N 4
  return $true
}

function Start-WallWatchdog {
  # Roda o Start-Wall.ps1 na sessao do usuario da parede (tarefa criada pelo instalador)
  if (Get-Pause) { return }          # pausada: nao reabre nada
  # tarefa ausente nao pode derrubar a resposta (o estado ja foi gravado; o Start-Wall aplica na proxima rodada)
  try { & schtasks.exe /Run /TN $WallTask 2>&1 | Out-Null } catch { Write-Diag "AVISO tarefa ${WallTask}: $($_.Exception.Message)" }
}

# ---------------------------------------------------------------- pausa da parede
function Get-Pause {
  $p = $Cache['pausa']
  if ($p -and $p.ate -and ([datetime]$p.ate) -le (Get-Date)) { return $null }   # venceu (o worker religa)
  return $p
}

# Fecha as janelas de todos os paineis (so os perfis do NOC)
function Stop-AllPanels {
  $like = "*$ProfilesDir\painel*"
  Get-CimInstance Win32_Process -Filter "Name='chrome.exe'" |
    Where-Object { $_.CommandLine -like $like } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}

function Request-AllShots([int]$Seg) { foreach ($k in 0..($PanelCount - 1)) { Request-Shot $k $Seg } }

function Stop-PanelWindow([int]$N) {
  $pattern = [regex]::Escape((Join-Path $ProfilesDir "painel$N")) + '(["\s]|$)'
  Get-CimInstance Win32_Process -Filter "Name='chrome.exe'" |
    Where-Object { $_.CommandLine -match $pattern } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}

function Invoke-PanelReopen([int]$N) {
  Stop-PanelWindow $N
  Start-Sleep -Milliseconds 1500
  Start-WallWatchdog
  Request-Shot $N 12
}

# Aplica a mudanca de UM painel na parede. Retorna texto com o que foi feito.
function Invoke-PanelApply($New, $Old) {
  $n = [int]$New.n
  if (Get-Pause) { return "salvo (parede pausada: vale ao religar)" }
  if ($Old -and [math]::Abs([double]$New.zoom - [double]$Old.zoom) -gt 0.001) {
    Invoke-PanelReopen $n
    return "reaberto (zoom mudou)"
  }
  if (-not $Old -or $New.url -ne $Old.url) {
    if (Invoke-PanelNavigate $n $New.url) { Request-Shot $n 4; return "link trocado" }
    Start-WallWatchdog
    return "janela offline - o watchdog reabre com o link novo"
  }
  return "sem mudanca na parede"
}

# Mosaico em vigor -> cache lido pelo worker e pelo /api/status
function Update-MosaicCache($Mosaic) {
  $tiles = Get-Tiles
  $tw = @{}
  foreach ($a in @($Mosaic)) {
    $t = $tiles | Where-Object { $_.n -eq [int]$a.n } | Select-Object -First 1
    $cols = if ($t) { [math]::Round($a.w / $t.w) } else { 2 }
    $tw[[int]$a.n] = [int](480 * [math]::Min(2, [math]::Max(1, $cols)))
  }
  $Cache['thumbW'] = $tw
  $Cache['absorvidos'] = Get-AbsorbedMap $Mosaic
  $Cache['mosaicoSig'] = Get-MosaicSig $Mosaic
}

function Get-VisiblePanels {
  $abs = $Cache['absorvidos']; if (-not $abs) { $abs = @{} }
  $vz = $Cache['vazios']; if (-not $vz) { $vz = @{} }
  return @(0..($PanelCount - 1) | Where-Object { -not $abs.ContainsKey($_) -and -not $vz.ContainsKey($_) })
}

# Paineis cujas areas do mosaico mudam entre dois mosaicos (essas janelas sao reabertas)
function Get-MosaicAffected($Old, $New) {
  $oldS = @{}; foreach ($a in @($Old | Where-Object { $_ })) { $oldS[(Get-AreaSig $a)] = $a }
  $newS = @{}; foreach ($a in @($New | Where-Object { $_ })) { $newS[(Get-AreaSig $a)] = $a }
  $af = @{}
  foreach ($k in $oldS.Keys) { if (-not $newS.ContainsKey($k)) { foreach ($p in $oldS[$k].paineis) { $af[[int]$p] = 1 } } }
  foreach ($k in $newS.Keys) { if (-not $oldS.ContainsKey($k)) { foreach ($p in $newS[$k].paineis) { $af[[int]$p] = 1 } } }
  return $af
}

# Aplica um estado completo (paineis + mosaico). Paineis de areas que mudaram sao reabertos
# (a janela muda de tamanho/zoom); os demais so trocam de link, como sempre.
function Set-WallState($cfg, $NovosPaineis, $NovoMosaico) {
  $novos = @(Copy-Deep @($NovosPaineis) | Sort-Object { [int]$_.n })
  $NovoMosaico = @($NovoMosaico | Where-Object { $_ })
  $afetados = Get-MosaicAffected (Get-Mosaic $cfg) $NovoMosaico
  $absNovo = Get-AbsorbedMap $NovoMosaico
  $results = @()
  foreach ($np in $novos) {
    $n = [int]$np.n
    if ($afetados.ContainsKey($n) -or $absNovo.ContainsKey($n)) { continue }   # reaberto abaixo / fica fechado
    $op = $cfg.paineis | Where-Object { [int]$_.n -eq $n } | Select-Object -First 1
    $results += "P${n}: " + (Invoke-PanelApply $np $op)
  }
  $cfg.paineis = $novos
  $cfg.mosaico = $NovoMosaico
  Save-Config $cfg
  Update-MosaicCache $NovoMosaico
  $lista = @($afetados.Keys | Sort-Object)
  if ($lista.Count) {
    if (Get-Pause) { $results += "mosaico salvo (parede pausada: vale ao religar)" }
    else {
      foreach ($n in $lista) { Stop-PanelWindow $n }
      Start-Sleep -Milliseconds 1500
      Start-WallWatchdog
      foreach ($n in $lista) { if (-not $absNovo.ContainsKey($n)) { Request-Shot $n 15 } }
      $results += "mosaico aplicado (janelas reabertas: $($lista -join ','))"
    }
  }
  return @{ detalhes = $results; afetados = $lista }
}

# Desfazer de acoes que mexem no mosaico/cenario: o servidor guarda o estado anterior (15 min)
$UndoSnaps = @{}
function New-UndoSnapshot($cfg, [string]$MinRole) {
  foreach ($k in @($UndoSnaps.Keys)) { if ($UndoSnaps[$k].exp -lt (Get-Date)) { $UndoSnaps.Remove($k) } }
  $id = (New-Token).Substring(0, 20)
  $UndoSnaps[$id] = @{
    paineis = @(Copy-Deep @($cfg.paineis)); mosaico = @(Copy-Deep @(Get-Mosaic $cfg))
    cenarioAtivo = $cfg.cenarioAtivo; papel = $MinRole; exp = (Get-Date).AddMinutes(15)
  }
  return $id
}

# ---------------------------------------------------------------- cenario: aplicar (botao e rodizio)
function Get-ScenarioMosaic($cfg, $cen) {
  # cenario antigo (sem mosaico) = todos os paineis separados
  $mosCen = @(); if ($cen.PSObject.Properties['mosaico']) { $mosCen = @($cen.mosaico | Where-Object { $_ }) }
  $tm = Test-Mosaic (Get-Tiles) $mosCen
  if ($tm.erro) { return @{ mosaico = @(Get-Mosaic $cfg); aviso = " Mosaico do cenario ignorado ($($tm.erro))." } }
  return @{ mosaico = @($tm.mosaico); aviso = '' }
}
function Invoke-ScenarioApply($cfg, $cen) {
  $m = Get-ScenarioMosaic $cfg $cen
  # paineis que o cenario nao define ficam como estao
  $novos = @($cfg.paineis | Where-Object { $n0 = [int]$_.n; -not ($cen.paineis | Where-Object { [int]$_.n -eq $n0 }) }) + @($cen.paineis)
  $cfg.cenarioAtivo = [string]$cen.id
  $r = Set-WallState $cfg $novos $m.mosaico
  return @{ detalhes = $r.detalhes; afetados = $r.afetados; aviso = $m.aviso }
}

# ---------------------------------------------------------------- rodizio de cenarios (motor)
# Roda no laco principal (a cada <= 5 s). Estado so em memoria; a configuracao fica no paineis.json.
$RotCfg = $null
$Rot = @{ fase = 'desligado'; trocaEm = $null; proximo = $null; preparado = $false; preEm = $null; preQtd = 0
          shotsEm = $null; segDesde = $null; liberado = $false; motivo = ''; segTipo = $null; liberadoMod = $false; ultimaTroca = (Get-Date); erro = $null; foraAplicado = $false; hist = @() }

function Get-RotSeg($rc, [string]$Id) {
  $it = @($rc.itens | Where-Object { $_.id -eq $Id }) | Select-Object -First 1
  if ($it -and [int]$it.seg -ge 30) { return [int]$it.seg }
  return [int]$rc.padraoSeg
}
# proximo da lista (o ativo fora da lista: volta para o primeiro)
function Get-RotNext($rc) {
  $ids = @($rc.itens | ForEach-Object { $_.id })
  if (-not $ids.Count) { return $null }
  $i = [array]::IndexOf([string[]]$ids, [string]$rc.cenarioAtivo)
  return $ids[($i + 1) % $ids.Count]
}
# Dentro do horario da agenda? (aceita virar a meia-noite: 19:00 -> 07:00; dias = dia em que a janela comeca)
function Test-RotAgenda($ag, [datetime]$Now) {
  if (-not $ag -or -not $ag.ativo) { return $true }
  try { $ini = [TimeSpan]::Parse([string]$ag.inicio); $fim = [TimeSpan]::Parse([string]$ag.fim) } catch { return $true }
  $t = $Now.TimeOfDay; $dia = $Now.Date
  if ($ini -lt $fim) { if ($t -lt $ini -or $t -ge $fim) { return $false } }
  elseif ($ini -gt $fim) {
    if ($t -lt $fim) { $dia = $Now.Date.AddDays(-1) }
    elseif ($t -lt $ini) { return $false }
  }
  $dias = @($ag.dias | ForEach-Object { [int]$_ })
  return (-not $dias.Count -or ($dias -contains [int]$dia.DayOfWeek))
}
# Paineis com vermelho acima do limite, medidos depois da ultima troca (miniatura do cenario atual)
function Get-RotRed($rc) {
  $lim = $Rot.ultimaTroca.AddSeconds(15)
  $out = @()
  foreach ($n in (Get-VisiblePanels)) {
    $r = $Cache["red$n"]
    if ($r -and $r.t -ge $lim -and [double]$r.pct -ge $rc.vermelhoPct) { $out += "$n ($($r.pct)%)" }
  }
  return $out
}
function Request-VisibleShots([int]$Seg) { foreach ($n in (Get-VisiblePanels)) { Request-Shot $n $Seg } }

# Zera o relogio (cenario aplicado na mao, rodizio ligado/religado, parede religada)
function Reset-Rotation {
  if ($Rot.fase -eq 'segurando') { $Rot.fase = 'rodando' }
  $Rot.trocaEm = $null; $Rot.preparado = $false; $Rot.preEm = $null; $Rot.shotsEm = $null; $Rot.segDesde = $null; $Rot.liberado = $false; $Rot.motivo = ''
  $Rot.segTipo = $null; $Rot.liberadoMod = $false
  $script:Prerender.Clear()
}

# Pre-carrega o proximo cenario nos paineis que so vao trocar de link (mesmo zoom e mesma area do mosaico)
function Invoke-RotPreload([string]$Id) {
  $cfg = Get-Config
  $cen = $cfg.cenarios | Where-Object { $_.id -eq $Id } | Select-Object -First 1
  if (-not $cen) { return 0 }
  $m = Get-ScenarioMosaic $cfg $cen
  $af = Get-MosaicAffected (Get-Mosaic $cfg) $m.mosaico
  $absNovo = Get-AbsorbedMap $m.mosaico
  $absAgora = $Cache['absorvidos']; if (-not $absAgora) { $absAgora = @{} }
  $qtd = 0
  foreach ($np in @($cen.paineis)) {
    $n = [int]$np.n
    if ($n -ge $PanelCount -or $af.ContainsKey($n) -or $absNovo.ContainsKey($n) -or $absAgora.ContainsKey($n) -or -not [string]$np.url) { continue }
    $op = $cfg.paineis | Where-Object { [int]$_.n -eq $n } | Select-Object -First 1
    if (-not $op -or -not [string]$op.url -or [string]$op.url -eq [string]$np.url) { continue }
    if ([math]::Abs([double]$np.zoom - [double]$op.zoom) -gt 0.001) { continue }
    try { if (Invoke-PanelPrerender $n (Add-GrafanaKiosk (Add-GrafanaOrgId ([string]$np.url)))) { $qtd++ } } catch {}
  }
  return $qtd
}

function Invoke-RotSwitch([string]$Id, [string]$Por) {
  $cfg = Get-Config
  $cen = $cfg.cenarios | Where-Object { $_.id -eq $Id } | Select-Object -First 1
  if (-not $cen) { $Rot.erro = "cenario $Id nao existe mais"; Reset-Rotation; return $null }
  $de = [string]$cfg.cenarioAtivo
  $pre = $Prerender.Count
  $r = Invoke-ScenarioApply $cfg $cen
  $Rot.ultimaTroca = Get-Date; $Rot.erro = $null; $Rot.foraAplicado = $false
  Reset-Rotation
  $script:Prerender.Clear()
  $txt = "$((Get-Date).ToString('dd/MM HH:mm:ss')) $($cen.nome)" + $(if ($Por) { " ($Por)" } else { '' }) + $(if ($pre) { " - $pre pre-carregado(s)" } else { '' })
  $Rot.hist = @(@($txt) + @($Rot.hist) | Select-Object -First 20)
  Write-Diag "RODIZIO $de -> $Id por=$(if ($Por) { $Por } else { 'tempo' }) precarga=$pre :: $($r.detalhes -join '; ')$($r.aviso)"
  return $r
}

function Invoke-RotationTick {
  $rc = $script:RotCfg
  $now = Get-Date
  if (-not $rc -or -not $rc.ativo -or @($rc.itens).Count -lt 1) { if ($Rot.fase -ne 'desligado') { $Rot.fase = 'desligado'; Reset-Rotation }; return }
  if ($script:SetupPending) { return }
  if (Get-Pause) { if ($Rot.fase -ne 'paredePausada') { $Rot.fase = 'paredePausada'; Reset-Rotation }; return }
  if ($rc.pausado) { if ($Rot.fase -ne 'pausado') { $Rot.fase = 'pausado'; Reset-Rotation }; return }
  if (-not (Test-RotAgenda $rc.agenda $now)) {
    if ($Rot.fase -ne 'foraHorario') { $Rot.fase = 'foraHorario'; Reset-Rotation }
    # fora do horario: deixa um cenario fixo (se escolhido), uma vez so
    $fc = [string]$rc.agenda.foraCenario
    if ($fc -and -not $Rot.foraAplicado -and $rc.nomes.ContainsKey($fc)) {
      $Rot.foraAplicado = $true
      if ($rc.cenarioAtivo -ne $fc) { [void](Invoke-RotSwitch $fc 'fora do horario') ; $Rot.foraAplicado = $true }
    }
    return
  }
  $Rot.foraAplicado = $false
  if ($Rot.fase -notin 'rodando', 'segurando') { $Rot.fase = 'rodando'; Reset-Rotation }
  $next = Get-RotNext $rc
  $Rot.proximo = $next
  if (-not $Rot.trocaEm) { $Rot.trocaEm = $now.AddSeconds((Get-RotSeg $rc $rc.cenarioAtivo)) }
  if (@($rc.itens).Count -lt 2 -and $rc.cenarioAtivo -eq $next) { return }     # um cenario so: nada para trocar
  $preSeg = if ($rc.preCarregar) { 30 } else { 0 }

  # alguem trocou paineis e ainda nao salvou no cenario: espera (no maximo 15 min) para nao jogar a troca fora
  if ($Rot.fase -eq 'rodando' -and $rc.modificado -and -not $Rot.liberadoMod -and $now -ge $Rot.trocaEm.AddSeconds(-($preSeg + 5))) {
    $nm = $rc.nomes[$rc.cenarioAtivo]
    $Rot.fase = 'segurando'; $Rot.segTipo = 'mod'; $Rot.segDesde = $now; $Rot.motivo = "alteracoes nao salvas em $nm"
    $Rot.preparado = $false; $script:Prerender.Clear()
    Write-Diag "RODIZIO segurando: $($Rot.motivo)"
  }
  if ($Rot.fase -eq 'segurando' -and $Rot.segTipo -eq 'mod') {
    $estourou = ($now - $Rot.segDesde).TotalMinutes -ge 15
    if ($rc.modificado -and -not $estourou) { return }
    Write-Diag "RODIZIO segue: $(if ($estourou) { 'alteracoes nao salvas ha 15 min' } else { 'alteracoes salvas ou descartadas' })"
    $Rot.fase = 'rodando'; $Rot.motivo = ''; $Rot.segDesde = $null; $Rot.segTipo = $null; $Rot.liberadoMod = $true
    $Rot.trocaEm = $now.AddSeconds([math]::Max(5, $preSeg))
  }

  if ($rc.segurarVermelho) {
    # miniaturas novas de todos os paineis um pouco antes da decisao
    if (-not $Rot.shotsEm -and $now -ge $Rot.trocaEm.AddSeconds(-($preSeg + 20))) { $Rot.shotsEm = $now; Request-VisibleShots 0 }
    if ($Rot.fase -eq 'rodando' -and -not $Rot.preparado -and -not $Rot.liberado -and $now -ge $Rot.trocaEm.AddSeconds(-$preSeg)) {
      $red = @(Get-RotRed $rc)
      if ($red.Count) { $Rot.fase = 'segurando'; $Rot.segDesde = $now; $Rot.motivo = "vermelho no(s) painel(is) $($red -join ', ')"; Write-Diag "RODIZIO segurando: $($Rot.motivo)" }
    }
    if ($Rot.fase -eq 'segurando') {
      if (($now - $Rot.shotsEm).TotalSeconds -ge 30) { $Rot.shotsEm = $now; Request-VisibleShots 0 }
      $red = @(Get-RotRed $rc)
      $estourou = $rc.segurarMaxMin -gt 0 -and ($now - $Rot.segDesde).TotalMinutes -ge $rc.segurarMaxMin
      if ($red.Count -and -not $estourou) { $Rot.motivo = "vermelho no(s) painel(is) $($red -join ', ')"; return }
      Write-Diag "RODIZIO segue: $(if ($estourou) { "segurou o maximo de $($rc.segurarMaxMin) min" } else { 'vermelho normalizou' })"
      $Rot.fase = 'rodando'; $Rot.motivo = ''; $Rot.segDesde = $null; $Rot.liberado = $true
      $Rot.trocaEm = $now.AddSeconds([math]::Max(5, $preSeg))
    }
  }
  if ($rc.preCarregar -and -not $Rot.preparado -and $now -ge $Rot.trocaEm.AddSeconds(-$preSeg)) {
    $Rot.preparado = $true; $Rot.preEm = $now
    try { $Rot.preQtd = Invoke-RotPreload $next } catch { $Rot.preQtd = 0; Write-Diag "RODIZIO pre-carga falhou: $($_.Exception.Message)" }
  }
  if ($now -ge $Rot.trocaEm) {
    try { [void](Invoke-RotSwitch $next '') } catch { $Rot.erro = $_.Exception.Message; Write-Diag "RODIZIO erro na troca: $($Rot.erro)"; Reset-Rotation }
  }
}

function Get-RotStatus {
  $rc = $script:RotCfg
  if (-not $rc) { return $null }
  $now = Get-Date
  $falta = if ($Rot.trocaEm -and $Rot.fase -eq 'rodando') { [int][math]::Max(0, ($Rot.trocaEm - $now).TotalSeconds) } else { $null }
  $nx = $Rot.proximo; if (-not $nx -and $rc.ativo) { $nx = Get-RotNext $rc }
  $fase = $Rot.fase
  if ($fase -eq 'rodando' -and @($rc.itens).Count -lt 2 -and $nx -eq $rc.cenarioAtivo) { $fase = 'umSo'; $falta = $null }
  return [ordered]@{
    ativo = [bool]$rc.ativo; fase = $fase; pausado = [bool]$rc.pausado; qtd = @($rc.itens).Count
    atual = $rc.cenarioAtivo; proximo = $nx; proximoNome = $(if ($nx) { $rc.nomes[$nx] } else { $null })
    trocaEm = $(if ($Rot.trocaEm) { $Rot.trocaEm.ToString('s') } else { $null }); faltaSeg = $falta
    motivo = $Rot.motivo; segTipo = $Rot.segTipo; segurandoDesde = $(if ($Rot.segDesde) { $Rot.segDesde.ToString('s') } else { $null })
    preCarregados = $(if ($Rot.preparado) { [int]$Rot.preQtd } else { $null }); erro = $Rot.erro
    agenda = $(if ($rc.agenda -and $rc.agenda.ativo) { "$($rc.agenda.inicio)-$($rc.agenda.fim)" } else { $null })
  }
}

# ---------------------------------------------------------------- HTTP
$Sessions = @{}   # token -> @{ usuario; papel; nome; exp }
$Fails    = @{}   # ip    -> @{ count; until }

function Send-Bytes($Ctx, [int]$Status, [byte[]]$Bytes, [string]$Type) {
  $res = $Ctx.Response
  $res.StatusCode = $Status
  $res.ContentType = $Type
  $res.Headers['X-Content-Type-Options'] = 'nosniff'
  $res.Headers['X-Frame-Options'] = 'DENY'
  $res.Headers['Referrer-Policy'] = 'no-referrer'
  $res.Headers['Cache-Control'] = 'no-store'
  $res.Headers['Strict-Transport-Security'] = 'max-age=31536000'
  $res.Headers['Content-Security-Policy'] = "default-src 'self'; img-src 'self' data: blob:; style-src 'self' 'unsafe-inline'; script-src 'self' 'unsafe-inline'; frame-ancestors 'none'"
  $res.ContentLength64 = $Bytes.Length
  $res.OutputStream.Write($Bytes, 0, $Bytes.Length)
}

function Send-Json($Ctx, [int]$Status, $Obj) {
  $json = ConvertTo-Json -InputObject $Obj -Depth 20 -Compress
  Send-Bytes $Ctx $Status ([Text.Encoding]::UTF8.GetBytes($json)) 'application/json; charset=utf-8'
}

function Read-Body($Ctx, [int]$MaxBytes = 65536) {
  $req = $Ctx.Request
  if ($req.ContentLength64 -gt $MaxBytes) { throw "Corpo da requisicao grande demais." }
  $sr = New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)
  $text = $sr.ReadToEnd()
  if (-not $text) { return [pscustomobject]@{} }
  return ($text | ConvertFrom-Json)
}

function Get-Session($Ctx) {
  $c = $Ctx.Request.Cookies['noc_sid']
  if (-not $c) { return $null }
  $s = $Sessions[$c.Value]
  if (-not $s) { return $null }
  if ($s.exp -lt (Get-Date)) { $Sessions.Remove($c.Value); return $null }
  return $s
}

function Remove-UserSessions([string]$User) {
  foreach ($k in @($Sessions.Keys)) { if ($Sessions[$k].usuario -eq $User -and ($Sessions[$k].origem -ne 'ad' -or $Sessions[$k].cadastrado)) { $Sessions.Remove($k) } }
}

function Test-Role($Sess, [string]$Min) { return ($RoleRank[$Sess.papel] -ge $RoleRank[$Min]) }

function Get-PublicUser($u) {
  return [pscustomobject]@{ usuario = $u.usuario; nome = $u.nome; papel = $u.papel; ativo = [bool]$u.ativo; criado = $u.criado; origem = $(if ($u.origem -eq 'ad') { 'ad' } else { 'local' }) }
}

# ---------------------------------------------------------------- login pelo Active Directory (LDAP)
# C:\NOC\Manager\ad.json = { ativo; servidores ("dc1.empresa.local,dc2..."); seguranca (negotiate|starttls|ldaps); porta;
#   verificarCert; dominio; baseDN; filtro ("...{username}..."); contaServico; senhaServico (DPAPI LocalMachine, base64);
#   grupos = { admin; operador; visualizador } (um ou mais por papel: nome ou DN, uma linha cada); foraGrupos; atualizado; por }
# Com conta de servico (como no OpenFlow): o Scry entra com ela, acha a pessoa pelo filtro, confere a senha da pessoa
# com um segundo bind e le os grupos (inclusive grupo dentro de grupo). Sem conta de servico, entra direto como a pessoa.
# Seguranca: negotiate = porta 389 com Kerberos/NTLM assinado e criptografado (a senha nao passa em texto);
# starttls = 389 com TLS; ldaps = 636 com TLS. O papel e o do grupo mais alto em que a pessoa esta.
# Tudo roda num runspace separado com limite de 25 s: um AD lento ou fora do ar nunca trava nem derruba o Scry.
$AdFile = Join-Path $ManagerDir 'ad.json'
$AdRoles = @('admin', 'operador', 'visualizador')
$AdEntropy = [Text.Encoding]::UTF8.GetBytes('Scry-AD-v1')
$AdDefaultFilter = '(&(objectCategory=person)(objectClass=user)(sAMAccountName={username}))'

function Get-AdConfig {
  $a = $null; try { $a = Read-JsonFile $AdFile } catch {}
  if (-not $a) { return $null }
  # ad.json da 1.15.0: ldaps (bool) e qualquerUsuario (bool)
  if (-not $a.seguranca) { $a | Add-Member -NotePropertyName seguranca -NotePropertyValue $(if ($a.ldaps) { 'ldaps' } else { 'negotiate' }) -Force }
  if ($null -eq $a.foraGrupos) { $a | Add-Member -NotePropertyName foraGrupos -NotePropertyValue $(if ($a.qualquerUsuario) { 'visualizador' } else { '' }) -Force }
  if ($null -eq $a.verificarCert) { $a | Add-Member -NotePropertyName verificarCert -NotePropertyValue $true -Force }
  if (-not $a.filtro) { $a | Add-Member -NotePropertyName filtro -NotePropertyValue $AdDefaultFilter -Force }
  return $a
}

function Get-PublicAd($a) {
  if (-not $a) {
    return @{ configurado = $false; ativo = $false; servidores = ''; seguranca = 'negotiate'; porta = $null; verificarCert = $true; dominio = ''; baseDN = ''
      filtro = $AdDefaultFilter; contaServico = ''; temSenhaServico = $false; grupos = @{ admin = ''; operador = ''; visualizador = '' }; foraGrupos = ''; filtroPadrao = $AdDefaultFilter }
  }
  return @{ configurado = $true; ativo = [bool]$a.ativo; servidores = [string]$a.servidores; seguranca = [string]$a.seguranca; porta = $a.porta
    verificarCert = [bool]$a.verificarCert; dominio = [string]$a.dominio; baseDN = [string]$a.baseDN; filtro = [string]$a.filtro
    contaServico = [string]$a.contaServico; temSenhaServico = [bool]$a.senhaServico; foraGrupos = [string]$a.foraGrupos; filtroPadrao = $AdDefaultFilter
    grupos = @{ admin = [string]$a.grupos.admin; operador = [string]$a.grupos.operador; visualizador = [string]$a.grupos.visualizador }
    atualizado = $a.atualizado; por = $a.por }
}

function Protect-AdSecret([string]$Plain) {
  return [Convert]::ToBase64String([Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::UTF8.GetBytes($Plain), $AdEntropy, 'LocalMachine'))
}
function Unprotect-AdSecret([string]$B64) {
  return [Text.Encoding]::UTF8.GetString([Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String($B64), $AdEntropy, 'LocalMachine'))
}

# Valida o que veio da tela e devolve a configuracao limpa (ou o texto do erro). $Old: a salva (para manter a senha).
function ConvertTo-AdConfig($b, $Old, [switch]$Teste) {
  $srv = @(([string]$b.servidores) -split '[,;\s]+' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
  if (-not $srv.Count) { return 'Informe o controlador de dominio (ex.: armazemad01.armazemdc.com.br).' }
  if ($srv.Count -gt 5) { return 'No maximo 5 controladores.' }
  foreach ($x in $srv) {
    if ($x -match '^(ldaps?://)') { return "Controlador: informe so o nome ($($x -replace '^ldaps?://', '' -replace '[:/].*$', '')), sem ldap:// e sem porta." }
    if ($x -notmatch '^[A-Za-z0-9]([A-Za-z0-9.-]{0,252})$') { return "Controlador invalido: $x (use o nome DNS ou o IP)." }
  }
  $seg = ([string]$b.seguranca).Trim().ToLower(); if (-not $seg) { $seg = 'negotiate' }
  if ($seg -notin @('negotiate', 'starttls', 'ldaps')) { return 'Seguranca invalida.' }
  $porta = $null
  if ("$($b.porta)".Trim()) {
    $p = 0; if (-not [int]::TryParse("$($b.porta)", [ref]$p) -or $p -lt 1 -or $p -gt 65535) { return 'Porta invalida.' }
    $porta = $p
  }
  $dom = ([string]$b.dominio).Trim()
  if ($dom -and $dom -notmatch '^[A-Za-z0-9][A-Za-z0-9.-]{0,252}$') { return 'Dominio invalido (ex.: armazemdc.com.br ou ARMAZEMDC). Em branco, o Scry descobre pela base DN.' }
  $base = ([string]$b.baseDN).Trim()
  if ($base.Length -gt 500 -or ($base -and $base -notmatch '^[A-Za-z]+=')) { return 'Base DN invalida (ex.: DC=armazemdc,DC=com,DC=br). Em branco, usa a raiz do dominio.' }
  $filtro = ([string]$b.filtro).Trim(); if (-not $filtro) { $filtro = $AdDefaultFilter }
  if ($filtro.Length -gt 500 -or $filtro -notmatch '^\(.*\)$' -or $filtro -notmatch '\{username\}') { return 'Filtro de usuario invalido: precisa estar entre parenteses e ter {username} (ex.: ' + $AdDefaultFilter + ').' }
  $svc = ([string]$b.contaServico).Trim()
  if ($svc.Length -gt 500) { return 'Conta de servico longa demais.' }
  $senhaEnc = $null
  if ($svc) {
    if ([string]$b.senhaServico) { $senhaEnc = Protect-AdSecret ([string]$b.senhaServico) }
    elseif ($Old -and $Old.senhaServico -and [string]$Old.contaServico -eq $svc) { $senhaEnc = [string]$Old.senhaServico }
    elseif (-not $Teste) { return 'Informe a senha da conta de servico.' }
    else { return 'Informe a senha da conta de servico para testar.' }
    if ($svc -match '=' -and $seg -eq 'negotiate') { return 'Conta de servico no formato DN (CN=...) precisa de StartTLS ou LDAPS. Com "Assinado (389)", use DOMINIO\conta ou conta@dominio.' }
  }
  $g = [ordered]@{}
  foreach ($r in $AdRoles) {
    $v = (@(([string]$b.grupos.$r) -split '[\r\n;]+' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) -join "`n")
    if ($v.Length -gt 2000) { return "Grupos de ${r}: texto longo demais." }
    $g[$r] = $v
  }
  $fora = ([string]$b.foraGrupos).Trim(); if ($fora -notin @('', 'visualizador', 'operador')) { return 'Opcao invalida para quem esta fora dos grupos.' }
  return [pscustomobject]@{ ativo = [bool]$b.ativo; servidores = ($srv -join ','); seguranca = $seg; porta = $porta; verificarCert = [bool]$b.verificarCert
    dominio = $dom; baseDN = $base; filtro = $filtro; contaServico = $svc; senhaServico = $senhaEnc; grupos = [pscustomobject]$g; foraGrupos = $fora }
}

# ---- daqui ate Invoke-AdCheck: roda no runspace do AD (sem acesso ao resto do Scry)
function ConvertTo-LdapFilterValue([string]$v) {
  $sb = New-Object Text.StringBuilder
  foreach ($ch in $v.ToCharArray()) {
    $n = [int]$ch
    if ($n -eq 92) { [void]$sb.Append('\5c') } elseif ($n -eq 42) { [void]$sb.Append('\2a') } elseif ($n -eq 40) { [void]$sb.Append('\28') }
    elseif ($n -eq 41) { [void]$sb.Append('\29') } elseif ($n -eq 0) { [void]$sb.Append('\00') } else { [void]$sb.Append($ch) }
  }
  return $sb.ToString()
}

# "joao", "EMPRESA\joao" ou "joao@empresa.local" -> nome da conta, dominio digitado e UPN
function Split-AdLogin([string]$Login) {
  $Login = $Login.Trim()
  if ($Login -match '^([^\\/@]{1,64})\\([^\\/@"\[\]:;|=+*?<>,]{1,104})$') { return @{ sam = $Matches[2]; dominio = $Matches[1]; upn = $null } }
  if ($Login -match '^([^\\/@"\[\]:;|=+*?<>,]{1,104})@([A-Za-z0-9.-]{1,253})$') { return @{ sam = $Matches[1]; dominio = $Matches[2]; upn = $Login } }
  if ($Login -match '^[^\\/@"\[\]:;|=+*?<>,]{1,104}$') { return @{ sam = $Login; dominio = $null; upn = $null } }
  return $null
}

function Get-AdAttr($Entry, [string]$Name) {
  foreach ($k in @($Entry.Attributes.AttributeNames)) {      # nome do atributo sem diferenciar maiusculas
    if ([string]$k -ieq $Name) { $v = $Entry.Attributes[[string]$k]; if ($v -and $v.Count) { return [string]$v[0] } }
  }
  return $null
}

# Primeiro controlador que responde (3 s cada): um DC fora do ar nao segura o login no tempo do TCP
function Find-AdServer($A, [int]$Port) {
  $erros = @()
  foreach ($h in @(([string]$A.servidores) -split ',')) {
    $tcp = New-Object Net.Sockets.TcpClient
    try {
      $t = $tcp.ConnectAsync($h, $Port)
      if ($t.Wait(3000) -and $tcp.Connected) { return $h }
      $erros += "${h}:$Port sem resposta"
    } catch { $erros += "${h}:${Port}: $($_.Exception.GetBaseException().Message)" }
    finally { $tcp.Dispose() }
  }
  throw "Nenhum controlador respondeu ($($erros -join '; ')). Confira o nome do controlador, a porta e o firewall."
}

# Conexao autenticada. Credencial: DN (CN=...) = bind simples (so com TLS); DOMINIO\x ou x@dominio = Negotiate
# sem TLS, simples com TLS (o AD aceita os dois formatos no bind simples).
function Connect-Ldap($A, [string]$Server, [int]$Port, [string]$User, [string]$Pass) {
  $tls = $A.seguranca -ne 'negotiate'
  $id = New-Object DirectoryServices.Protocols.LdapDirectoryIdentifier($Server, $Port, $true, $false)
  $conn = New-Object DirectoryServices.Protocols.LdapConnection($id)
  $conn.Timeout = [TimeSpan]::FromSeconds(10)
  $conn.SessionOptions.ProtocolVersion = 3
  $conn.SessionOptions.ReferralChasing = [DirectoryServices.Protocols.ReferralChasingOptions]::None
  if ($tls -and -not $A.verificarCert) { try { $conn.SessionOptions.VerifyServerCertificate = [ScryLdapTls]::Any } catch {} }
  if ($A.seguranca -eq 'ldaps') { $conn.SessionOptions.SecureSocketLayer = $true }
  elseif ($A.seguranca -eq 'starttls') {
    try { $conn.SessionOptions.StartTransportLayerSecurity($null) }
    catch { $conn.Dispose(); throw "StartTLS recusado por ${Server}: $($_.Exception.GetBaseException().Message)$(if ($A.verificarCert) { ' (se o certificado do controlador nao e confiavel neste PC, desmarque Verificar o certificado)' })" }
  }
  if ($User -match '=') {
    $conn.AuthType = [DirectoryServices.Protocols.AuthType]::Basic
    $conn.Credential = New-Object Net.NetworkCredential($User, $Pass)
  } elseif ($tls) {
    $conn.AuthType = [DirectoryServices.Protocols.AuthType]::Basic
    $conn.Credential = New-Object Net.NetworkCredential($User, $Pass)
  } else {
    $conn.AuthType = [DirectoryServices.Protocols.AuthType]::Negotiate
    $conn.SessionOptions.Signing = $true; $conn.SessionOptions.Sealing = $true
    if ($User -match '^([^\\]+)\\(.+)$') { $conn.Credential = New-Object Net.NetworkCredential($Matches[2], $Pass, $Matches[1]) }
    else { $conn.Credential = New-Object Net.NetworkCredential($User, $Pass) }
  }
  try { $conn.Bind() } catch { $conn.Dispose(); throw }
  return $conn
}

function Test-LdapBadPassword($Err) {
  $e = $Err.Exception; while ($e) { if ($e -is [DirectoryServices.Protocols.LdapException] -and $e.ErrorCode -eq 49) { return $true }; $e = $e.InnerException }
  return $false
}

# Entra no AD e diz qual papel a pessoa tem no Scry.
# Devolve @{ ok; msg; usuario; nome; papel; grupos (papel -> texto); servidor; infra (AD/config com problema); negado (sem grupo) }
function Invoke-AdCheck($A, [string]$Login, [string]$Senha) {
  if (-not $Login) {
    # so a conexao (e a conta de servico, se houver)
    $port = if ($A.porta) { [int]$A.porta } elseif ($A.seguranca -eq 'ldaps') { 636 } else { 389 }
    try { $srv = Find-AdServer $A $port } catch { return @{ ok = $false; infra = $true; msg = $_.Exception.Message } }
    if (-not $A.contaServico) { return @{ ok = $true; servidor = $srv; msg = "O controlador $srv respondeu na porta $port. Para conferir login e grupos, informe um usuario de teste." } }
    $conn = $null
    try {
      $conn = Connect-Ldap $A $srv $port ([string]$A.contaServico) ([string]$A.senhaServico)
      $base = [string]$A.baseDN
      if (-not $base) {
        $rq = New-Object DirectoryServices.Protocols.SearchRequest('', '(objectClass=*)', [DirectoryServices.Protocols.SearchScope]::Base, [string[]]@('defaultNamingContext'))
        $base = Get-AdAttr ($conn.SendRequest($rq)).Entries[0] 'defaultNamingContext'
      }
      $rq = New-Object DirectoryServices.Protocols.SearchRequest($base, '(objectClass=*)', [DirectoryServices.Protocols.SearchScope]::Base, [string[]]@('distinguishedName'))
      [void]$conn.SendRequest($rq)
      return @{ ok = $true; servidor = $srv; msg = "Conectou em $srv e a conta de servico entrou. Base DN $base encontrada. Para conferir login e grupos, informe um usuario de teste." }
    } catch {
      if (Test-LdapBadPassword $_) { return @{ ok = $false; infra = $true; servidor = $srv; msg = "O AD recusou a conta de servico ($($A.contaServico)): confira o DN/usuario e a senha dela." } }
      $m = $_.Exception.GetBaseException().Message
      if ($_.Exception -is [DirectoryServices.Protocols.LdapException] -and $_.Exception.ServerErrorMessage) { $m += " ($($_.Exception.ServerErrorMessage))" }
      if ($m -match '(?i)no such object|0000208D') { $m += ' A Base DN nao existe: use a raiz, ex.: DC=armazemdc,DC=com,DC=br.' }
      return @{ ok = $false; infra = $true; servidor = $srv; msg = "Erro do AD ($srv): $m" }
    } finally { if ($conn) { $conn.Dispose() } }
  }
  $L = Split-AdLogin $Login
  if (-not $L) { return @{ ok = $false; msg = 'Usuario invalido.' } }
  if (-not $Senha) { return @{ ok = $false; msg = 'Informe a senha.' } }      # senha vazia = bind anonimo no LDAP: nunca aceitar
  $port = if ($A.porta) { [int]$A.porta } elseif ($A.seguranca -eq 'ldaps') { 636 } else { 389 }
  try { $srv = Find-AdServer $A $port } catch { return @{ ok = $false; infra = $true; msg = $_.Exception.Message } }
  # dominio para "joao" sem dominio: o informado, senao o da base DN (DC=a,DC=b -> a.b), senao o do controlador
  $dom = [string]$A.dominio
  if (-not $dom -and $A.baseDN) { $dc = @([regex]::Matches([string]$A.baseDN, '(?i)\bDC=([^,]+)') | ForEach-Object { $_.Groups[1].Value }); if ($dc.Count) { $dom = $dc -join '.' } }
  if (-not $dom -and $srv -match '^[^.]+\.(.+\..+)$') { $dom = $Matches[1] }
  $conn = $null; $etapa = 'conectar'
  try {
    if ($A.contaServico) {
      $etapa = 'conta de servico'
      try { $conn = Connect-Ldap $A $srv $port ([string]$A.contaServico) ([string]$A.senhaServico) }
      catch {
        if (Test-LdapBadPassword $_) { return @{ ok = $false; infra = $true; servidor = $srv; msg = "O AD recusou a conta de servico ($($A.contaServico)): confira o DN/usuario e a senha dela." } }
        throw
      }
    } else {
      $etapa = 'login'
      $cu = if ($L.upn) { $L.upn } elseif ($L.dominio) { "$($L.dominio)\$($L.sam)" } elseif ($dom) { "$dom\$($L.sam)" } else { $L.sam }
      if ($A.seguranca -ne 'negotiate' -and -not $L.upn -and -not $L.dominio -and $dom -match '\.') { $cu = "$($L.sam)@$dom" }
      try { $conn = Connect-Ldap $A $srv $port $cu $Senha }
      catch {
        if (Test-LdapBadPassword $_) { return @{ ok = $false; msg = 'Usuario ou senha invalidos.'; servidor = $srv } }
        throw
      }
    }
    $etapa = 'base DN'
    $base = [string]$A.baseDN
    if (-not $base) {
      $rq = New-Object DirectoryServices.Protocols.SearchRequest('', '(objectClass=*)', [DirectoryServices.Protocols.SearchScope]::Base, [string[]]@('defaultNamingContext'))
      $base = Get-AdAttr ($conn.SendRequest($rq)).Entries[0] 'defaultNamingContext'
      if (-not $base) { return @{ ok = $false; infra = $true; servidor = $srv; msg = 'Nao consegui descobrir a raiz do dominio. Preencha a Base DN (ex.: DC=armazemdc,DC=com,DC=br).' } }
    }
    $etapa = 'procurar o usuario'
    $uf = if ($L.upn) { "(&(objectCategory=person)(objectClass=user)(userPrincipalName=$(ConvertTo-LdapFilterValue $L.upn)))" } else { ([string]$A.filtro).Replace('{username}', (ConvertTo-LdapFilterValue $L.sam)) }
    $rq = New-Object DirectoryServices.Protocols.SearchRequest($base, $uf, [DirectoryServices.Protocols.SearchScope]::Subtree, [string[]]@('sAMAccountName', 'displayName', 'userPrincipalName', 'userAccountControl'))
    $rs = $conn.SendRequest($rq)
    if ($rs.Entries.Count -lt 1) {
      $dica = if ($base -match '^(?i)CN=' -and $base -notmatch '^(?i)CN=Users,') { ' A Base DN parece ser o DN de uma conta (CN=...): use a raiz, ex.: DC=armazemdc,DC=com,DC=br.' } else { '' }
      return @{ ok = $false; msg = "Nao achei a conta '$($L.sam)' em $base com o filtro $uf.$dica"; servidor = $srv; infra = [bool]$A.contaServico }
    }
    if ($rs.Entries.Count -gt 1) { return @{ ok = $false; infra = $true; servidor = $srv; msg = "O filtro achou $($rs.Entries.Count) contas para '$($L.sam)'. Ajuste o filtro de usuario." } }
    $ue = $rs.Entries[0]
    $sam = Get-AdAttr $ue 'sAMAccountName'; if (-not $sam) { $sam = $L.sam }
    $nome = Get-AdAttr $ue 'displayName'; if (-not $nome) { $nome = $sam }
    $uac = 0; [void][int]::TryParse([string](Get-AdAttr $ue 'userAccountControl'), [ref]$uac)
    if ($uac -band 2) { return @{ ok = $false; msg = 'Conta desativada no AD.'; servidor = $srv } }
    if ($A.contaServico) {
      # confere a senha da pessoa com um bind dela (a conta de servico so procura)
      $etapa = 'senha do usuario'
      $upn = Get-AdAttr $ue 'userPrincipalName'
      $cu = if ($A.seguranca -ne 'negotiate') { $ue.DistinguishedName } elseif ($upn) { $upn } elseif ($dom) { "$dom\$sam" } else { $sam }
      try { $c2 = Connect-Ldap $A $srv $port $cu $Senha; $c2.Dispose() }
      catch {
        if (Test-LdapBadPassword $_) { return @{ ok = $false; msg = 'Usuario ou senha invalidos.'; servidor = $srv } }
        throw
      }
    }
    if ($A.papelFixo) {
      # usuario cadastrado no Scry com origem AD: o AD so confere a senha; o papel e o do cadastro
      return @{ ok = $true; msg = "Senha conferida no AD. $nome ($sam) esta cadastrado no Scry como $($A.papelFixo)."; usuario = $sam; nome = $nome; papel = [string]$A.papelFixo; servidor = $srv; cadastrado = $true }
    }
    $etapa = 'grupos'
    $userDn = ConvertTo-LdapFilterValue $ue.DistinguishedName
    $grupos = [ordered]@{}; $papel = $null
    foreach ($r in @('admin', 'operador', 'visualizador')) {
      $lista = @(([string]$A.grupos.$r) -split '[\r\n;]+' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
      if (-not $lista.Count) { $grupos[$r] = '-'; continue }
      $res = @()
      foreach ($g in $lista) {
        $gdn = $g
        if ($g -notmatch '^[A-Za-z]+=') {     # nome do grupo -> DN
          $gv = ConvertTo-LdapFilterValue $g
          $rq = New-Object DirectoryServices.Protocols.SearchRequest($base, "(&(objectClass=group)(|(sAMAccountName=$gv)(cn=$gv)))", [DirectoryServices.Protocols.SearchScope]::Subtree, [string[]]@('cn'))
          $gr = $conn.SendRequest($rq)
          if ($gr.Entries.Count -lt 1) { $res += "$g nao encontrado"; continue }
          $gdn = $gr.Entries[0].DistinguishedName
        }
        # 1.2.840.113556.1.4.1941 = LDAP_MATCHING_RULE_IN_CHAIN (vale grupo dentro de grupo)
        $rq = New-Object DirectoryServices.Protocols.SearchRequest($base, "(&(distinguishedName=$userDn)(memberOf:1.2.840.113556.1.4.1941:=$(ConvertTo-LdapFilterValue $gdn)))", [DirectoryServices.Protocols.SearchScope]::Subtree, [string[]]@('cn'))
        if (($conn.SendRequest($rq)).Entries.Count -gt 0) { $res += "$g sim"; if (-not $papel) { $papel = $r } } else { $res += "$g nao" }
      }
      $grupos[$r] = $res -join ', '
    }
    if (-not $papel -and $A.foraGrupos) { $papel = [string]$A.foraGrupos }
    if (-not $papel) { return @{ ok = $false; negado = $true; msg = 'Sua conta do AD nao esta em nenhum grupo liberado no Scry. Peca acesso a um administrador.'; usuario = $sam; nome = $nome; grupos = $grupos; servidor = $srv } }
    return @{ ok = $true; msg = "Entrou como $nome ($sam), papel $papel."; usuario = $sam; nome = $nome; papel = $papel; grupos = $grupos; servidor = $srv }
  } catch {
    $m = $_.Exception.GetBaseException().Message
    if ($_.Exception -is [DirectoryServices.Protocols.LdapException] -and $_.Exception.ServerErrorMessage) { $m += " ($($_.Exception.ServerErrorMessage))" }
    $dica = ''
    if ($m -match '(?i)strong|stronger|integrity|confidentiality') { $dica = ' O controlador exige conexao protegida: escolha StartTLS ou LDAPS, ou use "Assinado (389)" com DOMINIO\conta.' }
    elseif ($m -match '(?i)certificate|certificado|ssl|tls') { $dica = ' Problema no certificado/TLS: confira a porta (StartTLS 389, LDAPS 636) ou desmarque Verificar o certificado.' }
    elseif ($m -match '(?i)unavailable|indispon') { $dica = ' O controlador nao respondeu ao LDAP nessa porta/seguranca.' }
    return @{ ok = $false; infra = $true; servidor = $srv; msg = "Erro do AD ($etapa, $srv): $($m.TrimEnd('.')).$dica" }
  } finally { if ($conn) { $conn.Dispose() } }
}

# Tipos usados no runspace do AD (carregados uma vez no processo)
$script:AdReady = $false
function Initialize-AdTypes {
  if ($script:AdReady) { return }
  Add-Type -AssemblyName System.DirectoryServices.Protocols
  if (-not ('ScryLdapTls' -as [type])) {
    $refs = @([DirectoryServices.Protocols.LdapConnection].Assembly.Location)          # Windows PowerShell 5.1: X509Certificate ja vem no mscorlib
    if ($PSVersionTable.PSVersion.Major -ge 6) { $refs += [Security.Cryptography.X509Certificates.X509Certificate].Assembly.Location, 'System.Runtime', 'netstandard' }   # PS 7 (testes)
    Add-Type -ReferencedAssemblies ($refs | Select-Object -Unique) -TypeDefinition @"
using System.DirectoryServices.Protocols; using System.Security.Cryptography.X509Certificates;
public static class ScryLdapTls {
  static bool AcceptAll(LdapConnection c, X509Certificate x) { return true; }
  public static VerifyServerCertificateCallback Any { get { return AcceptAll; } }
}
"@
  }
  $fns = 'ConvertTo-LdapFilterValue', 'Split-AdLogin', 'Get-AdAttr', 'Find-AdServer', 'Connect-Ldap', 'Test-LdapBadPassword', 'Invoke-AdCheck'
  $script:AdScript = (($fns | ForEach-Object { "function $_ {`n$((Get-Item "function:$_").Definition)`n}" }) -join "`n") + "`n"
  $script:AdReady = $true
}

# Roda Invoke-AdCheck fora do laco do servidor, com limite de tempo. Nunca lanca excecao.
# $A: configuracao (com senhaServico cifrada, como no ad.json)
function Invoke-AdLogin($A, [string]$Login, [string]$Senha, [string]$PapelFixo = '', [int]$LimiteSeg = 25) {
  $ps = $null
  try {
    Initialize-AdTypes
    $cfg = @{ servidores = [string]$A.servidores; seguranca = [string]$A.seguranca; porta = $A.porta; verificarCert = [bool]$A.verificarCert
      dominio = [string]$A.dominio; baseDN = [string]$A.baseDN; filtro = $(if ($A.filtro) { [string]$A.filtro } else { $AdDefaultFilter }); contaServico = [string]$A.contaServico
      senhaServico = $(if ($A.contaServico -and $A.senhaServico) { Unprotect-AdSecret ([string]$A.senhaServico) } else { '' }); foraGrupos = [string]$A.foraGrupos
      grupos = @{ admin = [string]$A.grupos.admin; operador = [string]$A.grupos.operador; visualizador = [string]$A.grupos.visualizador }; papelFixo = $PapelFixo }
    $ps = [PowerShell]::Create()
    [void]$ps.AddScript($script:AdScript + 'Invoke-AdCheck $args[0] $args[1] $args[2]').AddArgument($cfg).AddArgument($Login).AddArgument($Senha)
    $h = $ps.BeginInvoke()
    if (-not $h.AsyncWaitHandle.WaitOne($LimiteSeg * 1000)) {
      [void]$ps.BeginStop($null, $null); $ps = $null      # nao espera o Stop: o runspace morre sozinho
      return @{ ok = $false; infra = $true; msg = "O AD nao respondeu em $LimiteSeg s." }
    }
    $out = @($ps.EndInvoke($h))
    if ($ps.Streams.Error.Count -and -not $out.Count) { return @{ ok = $false; infra = $true; msg = "Erro no login pelo AD: $($ps.Streams.Error[0].Exception.Message)" } }
    $r = $out | Where-Object { $_ -is [hashtable] } | Select-Object -Last 1
    if (-not $r) { return @{ ok = $false; infra = $true; msg = 'Erro no login pelo AD: resposta vazia.' } }
    return $r
  } catch {
    return @{ ok = $false; infra = $true; msg = "Erro no login pelo AD: $($_.Exception.GetBaseException().Message)" }
  } finally { if ($ps) { $ps.Dispose() } }
}

# Usuario cadastrado com origem AD que corresponde ao login digitado (joao, DOMINIO\joao ou joao@dominio)
function Find-AdUser([string]$Login) {
  $L = Split-AdLogin $Login
  if (-not $L) { return $null }
  return ((Get-Users).usuarios | Where-Object { $_.origem -eq 'ad' -and $_.usuario -eq $L.sam } | Select-Object -First 1)
}

function Remove-AdSessions { foreach ($k in @($Sessions.Keys)) { if ($Sessions[$k].origem -eq 'ad') { $Sessions.Remove($k) } } }

# ---------------------------------------------------------------- Grafana: login automatico dos paineis
# C:\NOC\grafana.json = { url; usuario; senha (DPAPI LocalMachine + entropia, base64); atualizado; por }
# O arquivo fica legivel so para SYSTEM, Administradores e o usuario da parede (o Start-Wall.ps1 decifra).
$GrafanaFile = Join-Path $Root 'grafana.json'
$GrafanaEntropy = [Text.Encoding]::UTF8.GetBytes('Scry-Grafana-v1')
Add-Type -AssemblyName System.Security

function Protect-GrafanaSecret([string]$Plain) {
  $b = [Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::UTF8.GetBytes($Plain), $GrafanaEntropy, 'LocalMachine')
  return [Convert]::ToBase64String($b)
}
function Unprotect-GrafanaSecret([string]$B64) {
  $b = [Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String($B64), $GrafanaEntropy, 'LocalMachine')
  return [Text.Encoding]::UTF8.GetString($b)
}
function Get-GrafanaConfig { try { return (Read-JsonFile $GrafanaFile) } catch { return $null } }

# Endereco base do Grafana (ex.: https://grafana.empresa.com ou https://servidor/grafana); $null se invalido
function ConvertTo-GrafanaBase([string]$Url) {
  $Url = $Url.Trim()
  if ($Url -notmatch '^https?://') { return $null }
  $u = $null
  if (-not [Uri]::TryCreate($Url, 'Absolute', [ref]$u)) { return $null }
  if ($u.Query -or $u.Fragment -or $u.UserInfo) { return $null }
  return ($u.GetLeftPart('Authority') + $u.AbsolutePath).TrimEnd('/')
}

function Set-GrafanaAcl {
  if (-not (Test-Path $GrafanaFile)) { return }
  $grant = @('*S-1-5-18:F', '*S-1-5-32-544:F')
  $wall = $null
  try { $wall = (Get-ScheduledTask -TaskName $WallTask -ErrorAction Stop).Principal.UserId } catch {}
  if ($wall) { $grant += "${wall}:R" }
  $out = & icacls.exe $GrafanaFile /inheritance:r /grant:r @grant 2>&1
  if ($LASTEXITCODE -ne 0) { Write-Diag "AVISO permissoes do grafana.json: $out" }
}

function Save-GrafanaConfig([string]$Base, [string]$Usuario, [string]$Senha, [string]$Who) {
  $old = Get-GrafanaConfig
  $enc = if ($Senha) { Protect-GrafanaSecret $Senha } elseif ($old) { [string]$old.senha } else { $null }
  if (-not $enc) { throw 'Informe a senha do Grafana.' }
  Write-JsonFile $GrafanaFile ([pscustomobject]@{ url = $Base; usuario = $Usuario; senha = $enc; atualizado = (Get-Date -Format s); por = $Who })
  Set-GrafanaAcl
}

# Faz o mesmo login que a parede faz (POST <base>/login) e diz se o Grafana aceitou
function Test-GrafanaLogin([string]$Base, [string]$Usuario, [string]$Senha) {
  [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
  $body = @{ user = $Usuario; password = $Senha } | ConvertTo-Json -Compress
  try {
    $null = Invoke-WebRequest -Uri "$Base/login" -Method Post -ContentType 'application/json' -Body $body -UseBasicParsing -TimeoutSec 10 -MaximumRedirection 0
    return @{ ok = $true; msg = 'Login aceito pelo Grafana.' }
  } catch {
    $code = $null
    try { $code = [int]$_.Exception.Response.StatusCode } catch {}
    if ($code -eq 401) { return @{ ok = $false; msg = 'O Grafana recusou o usuario ou a senha.' } }
    if ($code) { return @{ ok = $false; msg = "O Grafana respondeu HTTP $code em $Base/login. O endereco esta certo?" } }
    return @{ ok = $false; msg = "Nao consegui conectar em ${Base}: $($_.Exception.Message)" }
  }
}

# ---------------------------------------------------------------- login automatico em outros sites
# C:\NOC\Manager\sites.json = { sites = @( { id; nome; base; usuario; senha (DPAPI LocalMachine + entropia, base64);
#   lembrar; campoUsuario; campoSenha; botao; atualizado; por } ) }
# Fica na pasta do gerenciador (so SYSTEM e Administradores leem). Quem preenche o login e o worker
# do gerenciador, pela porta de depuracao do Chrome: so quando o painel esta num link que comeca com
# o endereco cadastrado E a pagina mostra um campo de senha. A senha nunca volta pela API.
$SitesFile = Join-Path $ManagerDir 'sites.json'
$SiteEntropy = [Text.Encoding]::UTF8.GetBytes('Scry-Site-v1')

function Protect-SiteSecret([string]$Plain) {
  return [Convert]::ToBase64String([Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::UTF8.GetBytes($Plain), $SiteEntropy, 'LocalMachine'))
}
function Get-Sites {
  $d = $null; try { $d = Read-JsonFile $SitesFile } catch { Write-Diag "AVISO sites.json ilegivel: $($_.Exception.Message)" }
  if (-not $d) { return @() }
  return @($d.sites | Where-Object { $_ })
}
function Save-Sites($Lista) {
  Write-JsonFile $SitesFile ([pscustomobject]@{ sites = @($Lista) })
  Update-SitesCache @($Lista)
}
# O worker so recebe o necessario (a senha continua cifrada; ele decifra na hora de entrar)
function Update-SitesCache($Lista) {
  $Cache['sites'] = @($Lista | ForEach-Object {
    [pscustomobject]@{ id = [string]$_.id; nome = [string]$_.nome; base = [string]$_.base; usuario = [string]$_.usuario; senha = [string]$_.senha
      lembrar = [bool]$_.lembrar; campoUsuario = [string]$_.campoUsuario; campoSenha = [string]$_.campoSenha; botao = [string]$_.botao
      soPaineis = @($_.soPaineis | Where-Object { "$_" -match '^\d{1,2}$' } | ForEach-Object { [int]"$_" }) }
  })
}
# Endereco do site: o comeco dos links (ex.: http://10.20.20.6/boss). Ignora ?... e #...; $null se invalido
function ConvertTo-SiteBase([string]$Url) {
  $Url = $Url.Trim()
  if ($Url -notmatch '^https?://') { return $null }
  $u = $null
  if (-not [Uri]::TryCreate($Url, 'Absolute', [ref]$u)) { return $null }
  if ($u.UserInfo -or -not $u.Host) { return $null }
  return ($u.GetLeftPart('Authority') + $u.AbsolutePath).TrimEnd('/')
}
function Get-PublicSite($x) {
  $paineis = @(); $estado = @()
  for ($i = 0; $i -lt $PanelCount; $i++) {
    $sl = $Cache["slog$i"]
    if ($sl -and $sl.id -eq $x.id) { $paineis += $i; $estado += [pscustomobject]@{ n = $i; estado = $sl.estado; desde = $sl.desde; msg = $sl.msg } }
  }
  return [ordered]@{ id = $x.id; nome = $x.nome; base = $x.base; usuario = $x.usuario; temSenha = [bool]$x.senha; lembrar = [bool]$x.lembrar
    campoUsuario = $x.campoUsuario; campoSenha = $x.campoSenha; botao = $x.botao; atualizado = $x.atualizado; por = $x.por
    soPaineis = @($x.soPaineis | Where-Object { "$_" -match '^\d{1,2}$' } | ForEach-Object { [int]"$_" })
    paineis = $paineis; estado = $estado }
}
# Quem chama embrulha em [int[]]@(...): lista vazia sai da funcao como AutomationNull, que o ConvertTo-Json
# do PowerShell 5.1 grava como {} - e o {} lido de volta quebrava a conversao para numero (v1.12.0).
function Get-SoPaineis($b) { return @(@($b.soPaineis) | Where-Object { "$_" -match '^\d{1,2}$' } | ForEach-Object { [int]"$_" } | Sort-Object -Unique) }
# dois logins do mesmo endereco so convivem se valerem para paineis diferentes
function Test-SiteConflict($x, [string]$Base, $So) {
  if ([string]$x.base -ne $Base) { return $false }
  $a = @($x.soPaineis | Where-Object { "$_" -match '^\d{1,2}$' } | ForEach-Object { [int]"$_" })
  if (-not $a.Count -and -not @($So).Count) { return $true }
  if (-not $a.Count -or -not @($So).Count) { return $false }
  return [bool](@($a | Where-Object { @($So) -contains $_ }).Count)
}
function Test-SiteInput($b) {
  $nome = ([string]$b.nome).Trim()
  if (-not $nome -or $nome.Length -gt 60) { return 'Nome obrigatorio (ate 60 caracteres).' }
  if (-not (ConvertTo-SiteBase ([string]$b.base))) { return 'Endereco invalido. Exemplo: http://10.20.20.6/boss' }
  $u = ([string]$b.usuario).Trim()
  if (-not $u -or $u.Length -gt 200) { return 'Informe o usuario (ate 200 caracteres).' }
  if (([string]$b.senha).Length -gt 500) { return 'Senha longa demais.' }
  foreach ($v in @($b.soPaineis | Where-Object { $null -ne $_ })) { $i = 0; if ( -not [int]::TryParse([string]$v, [ref]$i) -or $i -lt 0 -or $i -ge $MaxPanels) { return 'Paineis invalidos: use numeros separados por virgula (ex.: 8, 12).' } }
  foreach ($k in 'campoUsuario', 'campoSenha', 'botao') { if (([string]$b.$k).Length -gt 300) { return "Campo '$k' longo demais (ate 300 caracteres)." } }
  return $null
}

# ---------------------------------------------------------------- certificado HTTPS e dominio
# C:\NOC\Manager\https.json = { dominio; thumbprint; assunto; vence; atualizado; por }
# O admin envia, pela tela, o certificado do dominio: um .pfx (com a senha) ou o certificado + a chave
# privada em PEM (e a cadeia, se vier separada). O Scry importa em LocalMachine\My (chave da maquina),
# poe os intermediarios em 'Autoridades Intermediarias' (raizes NAO entram na confianca do PC) e troca a
# associacao do http.sys nas portas HTTPS na hora, sem reiniciar. Se o netsh recusar, volta a anterior.
# O dominio passa a ser o endereco oficial (destino dos redirecionamentos), tambem depois de reiniciar.
$HttpsFile = Join-Path $ManagerDir 'https.json'
$SslAppId  = '{6f6b0c9e-4e2a-4c1b-9a77-0c4e1a5d2b11}'      # o mesmo do Install-NocManager.ps1
$X509 = 'Security.Cryptography.X509Certificates'

function Get-HttpsConfig { try { return (Read-JsonFile $HttpsFile) } catch { return $null } }
function Get-OfficialUrl([string]$Dominio) { return "https://$Dominio" + $(if ($MainPort -ne 443) { ":$MainPort" } else { '' }) }

# portas HTTPS do Scry: a principal e as extras (ex.: 8443 antiga, que so redireciona)
function Get-SslPorts {
  $p = @($MainPort)
  foreach ($x in @($ExtraPrefixes -split ',' | ForEach-Object { $_.Trim() })) {
    if ($x -match '^https://[^/:]+:(\d+)') { $p += [int]$Matches[1] } elseif ($x -match '^https://') { $p += 443 }
  }
  return @($p | Select-Object -Unique)
}
function Get-SslThumb([int]$Port) {
  $out = (& netsh.exe http show sslcert ipport="0.0.0.0:$Port" 2>&1 | Out-String)
  if ($LASTEXITCODE -eq 0 -and $out -match '\b([0-9a-fA-F]{40})\b') { return $Matches[1].ToUpper() }
  return $null
}
function Set-SslThumb([int]$Port, [string]$Thumb) {
  & netsh.exe http delete sslcert ipport="0.0.0.0:$Port" 2>&1 | Out-Null
  $out = & netsh.exe http add sslcert ipport="0.0.0.0:$Port" certhash=$Thumb appid=$SslAppId 2>&1
  if ($LASTEXITCODE -ne 0) { throw "o Windows (netsh) recusou o certificado na porta ${Port}: $((($out | Out-String) -replace '\s+', ' ').Trim())" }
}

# ---- DER minimo (nomes do certificado e conversao de chaves PEM para PKCS#8)
function Read-DerItem([byte[]]$B, [int]$Pos) {
  if ($Pos + 2 -gt $B.Length) { throw 'DER truncado' }
  $l = [int]$B[$Pos + 1]; $h = 2
  if ($l -ge 128) {
    $n = $l - 128; if ($n -lt 1 -or $n -gt 3) { throw 'DER invalido' }
    $l = 0; for ($i = 0; $i -lt $n; $i++) { $l = $l * 256 + $B[$Pos + 2 + $i] }; $h += $n
  }
  if ($Pos + $h + $l -gt $B.Length) { throw 'DER truncado' }
  return [pscustomobject]@{ tag = [int]$B[$Pos]; pos = $Pos; ini = $Pos + $h; len = $l; fim = $Pos + $h + $l }
}
function Get-DerChildren([byte[]]$B, $It) {
  $r = @(); $p = $It.ini
  while ($p -lt $It.fim) { $c = Read-DerItem $B $p; $r += $c; $p = $c.fim }
  return $r
}
function Get-DerBytes([byte[]]$B, [int]$Ini, [int]$Len) { $v = New-Object byte[] $Len; [Array]::Copy($B, $Ini, $v, 0, $Len); return ,$v }
function Join-Bytes { $r = New-Object Collections.Generic.List[byte]; foreach ($a in $args) { if ($a) { $r.AddRange([byte[]]$a) } }; return ,$r.ToArray() }
function New-Der([int]$Tag, [byte[]]$Body) {
  $n = $Body.Length; $len = New-Object Collections.Generic.List[byte]
  if ($n -lt 128) { $len.Add([byte]$n) }
  else { while ($n -gt 0) { $len.Insert(0, [byte]($n -band 255)); $n = $n -shr 8 }; $len.Insert(0, [byte](128 + $len.Count)) }
  return ,(Join-Bytes ([byte[]]@($Tag)) $len.ToArray() $Body)
}

# nomes DNS do certificado (extensao SAN); os navegadores ignoram o CN
function Get-CertDnsNames($C) {
  $ext = @($C.Extensions | Where-Object { $_.Oid.Value -eq '2.5.29.17' })[0]
  if (-not $ext) { return @() }
  $b = [byte[]]$ext.RawData
  return @(Get-DerChildren $b (Read-DerItem $b 0) | Where-Object { $_.tag -eq 0x82 } |
    ForEach-Object { [Text.Encoding]::ASCII.GetString($b, $_.ini, $_.len).ToLower() })
}
function Test-NameCovered($Nomes, [string]$Name) {
  foreach ($d in @($Nomes)) {
    if ($d -eq $Name) { return $true }
    if ($d.StartsWith('*.') -and $Name.EndsWith($d.Substring(1)) -and $Name.Split('.').Count -eq $d.Split('.').Count) { return $true }
  }
  return $false
}
function Get-CertCN([string]$Dn) { if ($Dn -match '(?:^|,\s*)CN=("[^"]*"|[^,]*)') { return $Matches[1].Trim('"') }; return ($Dn -replace ',.*$', '') }
function Get-CertInfo($C) {
  return [ordered]@{
    assunto = (Get-CertCN $C.Subject); emissor = (Get-CertCN $C.Issuer); nomes = @(Get-CertDnsNames $C)
    validoDe = $C.NotBefore.ToString('s'); validoAte = $C.NotAfter.ToString('s')
    dias = [int][math]::Floor(($C.NotAfter - (Get-Date)).TotalDays)
    autoassinado = ($C.Subject -eq $C.Issuer); thumbprint = $C.Thumbprint
  }
}

function Get-PemBlocks([string]$Text) {
  foreach ($m in [regex]::Matches($Text, '-----BEGIN ([A-Z0-9 ]+)-----([\s\S]*?)-----END \1-----')) {
    $body = $m.Groups[2].Value
    $b64 = ((@($body -split "`n") | Where-Object { $_ -notmatch ':' }) -join '') -replace '\s', ''
    [pscustomobject]@{ tipo = $m.Groups[1].Value; der = [Convert]::FromBase64String($b64); cifrada = ($body -match 'Proc-Type:\s*4,ENCRYPTED') }
  }
}
# certificados de um arquivo: PEM (um ou varios), DER (.cer/.crt) ou PKCS#7 (.p7b)
function Get-CertsFromBytes([byte[]]$B) {
  $txt = [Text.Encoding]::ASCII.GetString($B)
  if ($txt -match '-----BEGIN') {
    return @(Get-PemBlocks $txt | Where-Object { $_.tipo -match '^(X509 |TRUSTED )?CERTIFICATE$' } | ForEach-Object { New-Object "$X509.X509Certificate2" (,[byte[]]$_.der) })
  }
  $col = New-Object "$X509.X509Certificate2Collection"
  $col.Import($B)
  return @($col)
}
# chave privada PEM sem senha -> PKCS#8 (PRIVATE KEY, RSA PRIVATE KEY ou EC PRIVATE KEY)
function ConvertTo-Pkcs8([byte[]]$B) {
  $txt = [Text.Encoding]::ASCII.GetString($B)
  $k = @(Get-PemBlocks $txt | Where-Object { $_.tipo -match 'PRIVATE KEY$' })[0]
  if (-not $k) { throw 'O arquivo da chave nao tem uma chave privada em PEM (-----BEGIN PRIVATE KEY-----).' }
  if ($k.tipo -eq 'ENCRYPTED PRIVATE KEY' -or $k.cifrada) { throw 'A chave privada esta protegida por senha. Envie um .pfx, ou tire a senha da chave (openssl pkey -in chave.key -out chave-aberta.key).' }
  $d = [byte[]]$k.der
  switch ($k.tipo) {
    'PRIVATE KEY' { return ,$d }
    'RSA PRIVATE KEY' {
      $alg = New-Der 0x30 ([byte[]](0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01, 0x05, 0x00))
      return ,(New-Der 0x30 (Join-Bytes ([byte[]](0x02, 0x01, 0x00)) $alg (New-Der 0x04 $d)))
    }
    'EC PRIVATE KEY' {
      # SEC1: SEQUENCE { versao, chave, [0] curva, [1] publica } -> a curva vai para o AlgorithmIdentifier
      $kids = @(Get-DerChildren $d (Read-DerItem $d 0))
      $p0 = @($kids | Where-Object { $_.tag -eq 0xA0 })[0]
      if (-not $p0) { throw 'A chave EC nao diz qual e a curva. Envie um .pfx.' }
      $curva = Get-DerBytes $d $p0.ini $p0.len
      $corpo = New-Object Collections.Generic.List[byte]
      foreach ($c in $kids) { if ($c.tag -ne 0xA0) { $corpo.AddRange((Get-DerBytes $d $c.pos ($c.fim - $c.pos))) } }
      $sec1 = New-Der 0x30 $corpo.ToArray()
      $alg = New-Der 0x30 (Join-Bytes ([byte[]](0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01)) $curva)
      return ,(New-Der 0x30 (Join-Bytes ([byte[]](0x02, 0x01, 0x00)) $alg (New-Der 0x04 $sec1)))
    }
    default { throw "Tipo de chave nao suportado: $($k.tipo). Envie um .pfx." }
  }
}
# certificado + chave (PEM) -> PFX temporario (protegido por $Senha) com o certificado que combina com a chave
function New-PfxFromPem($Certs, [byte[]]$KeyBytes, [string]$Senha) {
  $p8 = ConvertTo-Pkcs8 $KeyBytes
  try { $key = [Security.Cryptography.CngKey]::Import($p8, [Security.Cryptography.CngKeyBlobFormat]::Pkcs8PrivateBlob) }
  catch { throw "Nao consegui ler a chave privada: $($_.Exception.InnerException.Message)$($_.Exception.Message)" }
  try {
    # a chave e temporaria (so na memoria): precisa poder ser exportada para virar PFX
    try { $key.SetProperty((New-Object Security.Cryptography.CngProperty('Export Policy', [BitConverter]::GetBytes([int]3), [Security.Cryptography.CngPropertyOptions]::None))) } catch {}
    $rsa = $key.AlgorithmGroup -eq [Security.Cryptography.CngAlgorithmGroup]::Rsa
    $ext = if ($rsa) { "$X509.RSACertificateExtensions" -as [type] } else { "$X509.ECDsaCertificateExtensions" -as [type] }
    if (-not $ext -or -not $ext.GetMethod('CopyWithPrivateKey')) { throw 'Este Windows tem um .NET antigo (precisa do 4.7.2 ou mais novo) para juntar certificado e chave. Envie um .pfx.' }
    $alg = if ($rsa) { New-Object Security.Cryptography.RSACng($key) } else { New-Object Security.Cryptography.ECDsaCng($key) }
    foreach ($c in @($Certs)) {
      $w = $null
      try { $w = $ext::CopyWithPrivateKey($c, $alg) } catch { continue }     # chave nao combina com este certificado
      return [pscustomobject]@{ pfx = $w.Export([Security.Cryptography.X509Certificates.X509ContentType]::Pkcs12, $Senha); folha = $c.Thumbprint }
    }
    throw 'A chave privada nao combina com nenhum certificado enviado.'
  } finally { $key.Dispose() }
}

# Valida, importa e associa nas portas HTTPS. $Extras = cadeia enviada a parte.
function Install-ScryCert([byte[]]$Pfx, [string]$Senha, $Extras, [string]$Dominio, [string]$Folha, [string]$Who, [string]$Ip) {
  $F = [Security.Cryptography.X509Certificates.X509KeyStorageFlags]
  $tmp = New-Object "$X509.X509Certificate2Collection"
  try {
    # 1) le sem guardar a chave, so para conferir
    try { $tmp.Import($Pfx, $Senha, $F::DefaultKeySet) }
    catch { throw "Nao consegui abrir o PFX: senha errada ou arquivo invalido ($($_.Exception.Message.Trim()))." }
    $leaf = @($tmp | Where-Object { $_.HasPrivateKey -and (-not $Folha -or $_.Thumbprint -eq $Folha) })[0]
    if (-not $leaf) { throw 'O PFX nao tem a chave privada do certificado.' }
    $now = Get-Date
    if ($leaf.NotAfter -le $now) { throw "O certificado venceu em $($leaf.NotAfter.ToString('dd/MM/yyyy'))." }
    if ($leaf.NotBefore -gt $now.AddMinutes(5)) { throw "O certificado so vale a partir de $($leaf.NotBefore.ToString('dd/MM/yyyy HH:mm'))." }
    $nomes = @(Get-CertDnsNames $leaf)
    if (-not $nomes.Count) { throw 'O certificado nao tem nomes DNS (SAN); os navegadores recusam certificado so com CN.' }
    if (-not $Dominio) {
      $cand = @($nomes | Where-Object { -not $_.StartsWith('*.') })
      if ($cand.Count -ne 1) { throw "Informe o dominio. O certificado vale para: $($nomes -join ', ')." }
      $Dominio = $cand[0]
    }
    if (-not (Test-NameCovered $nomes $Dominio)) { throw "O certificado nao cobre $Dominio. Ele vale para: $($nomes -join ', ')." }
    $eku = @($leaf.Extensions | Where-Object { $_.Oid.Value -eq '2.5.29.37' })[0]
    if ($eku) {
      $usos = @((New-Object "$X509.X509EnhancedKeyUsageExtension"($eku, $eku.Critical)).EnhancedKeyUsages | ForEach-Object { $_.Value })
      if ($usos -notcontains '1.3.6.1.5.5.7.3.1') { throw 'Este certificado nao e de servidor (falta o uso "Autenticacao do Servidor"). Peca um certificado de servidor web.' }
    }
    $cadeia = @(@($tmp | Where-Object { $_.Thumbprint -ne $leaf.Thumbprint }) + @($Extras | Where-Object { $_ -and $_.Thumbprint -ne $leaf.Thumbprint }))
    $aviso = $null
    if ($leaf.Subject -eq $leaf.Issuer) { $aviso = 'Este certificado e autoassinado: o navegador continua avisando.' }
    else {
      $ch = New-Object "$X509.X509Chain"
      $ch.ChainPolicy.RevocationMode = 'NoCheck'
      foreach ($x in $cadeia) { [void]$ch.ChainPolicy.ExtraStore.Add($x) }
      if (-not $ch.Build($leaf)) {
        $st = (@($ch.ChainStatus | ForEach-Object { $_.Status.ToString() }) | Select-Object -Unique) -join ', '
        $aviso = "Este PC nao conseguiu montar a cadeia ate uma autoridade confiavel ($st). Se a autoridade e a do AD, os PCs do dominio normalmente ja confiam nela; se for comercial, envie tambem a cadeia (intermediarios)."
      }
    }

    # 2) importa de verdade: chave na maquina, persistida
    $col = New-Object "$X509.X509Certificate2Collection"
    $col.Import($Pfx, $Senha, ($F::MachineKeySet -bor $F::PersistKeySet))
    $real = @($col | Where-Object { $_.HasPrivateKey -and $_.Thumbprint -eq $leaf.Thumbprint })[0]
    $real.FriendlyName = 'NOC Manager'
    $my = New-Object "$X509.X509Store"('My', 'LocalMachine'); $my.Open('ReadWrite')
    try { $my.Add($real) } finally { $my.Close() }
    $ca = New-Object "$X509.X509Store"('CA', 'LocalMachine'); $ca.Open('ReadWrite')
    try { foreach ($x in $cadeia) { if ($x.Subject -ne $x.Issuer) { $ca.Add($x) } } } finally { $ca.Close() }
    $thumb = $leaf.Thumbprint.ToUpper()
    if (-not (Get-Item -LiteralPath "Cert:\LocalMachine\My\$thumb" -ErrorAction SilentlyContinue).HasPrivateKey) { throw 'O certificado entrou no Windows sem a chave privada.' }

    # 3) troca nas portas; se alguma falhar, todas voltam para o anterior
    $ports = @(Get-SslPorts); $old = @{}
    foreach ($p in $ports) { $old[$p] = Get-SslThumb $p }
    try { foreach ($p in $ports) { Set-SslThumb $p $thumb } }
    catch {
      foreach ($p in $ports) { if ($old[$p]) { try { Set-SslThumb $p $old[$p] } catch {} } }
      throw "Nao consegui usar o certificado: $($_.Exception.Message). O anterior foi mantido."
    }
    # o anterior fica no Windows (para voltar, se precisar), mas deixa de ser o 'NOC Manager'
    Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.FriendlyName -eq 'NOC Manager' -and $_.Thumbprint -ne $thumb } |
      ForEach-Object { $_.FriendlyName = 'NOC Manager (anterior)' }

    $info = Get-CertInfo $real
    Write-JsonFile $HttpsFile ([pscustomobject]@{ dominio = $Dominio; thumbprint = $thumb; assunto = $info.assunto; vence = $real.NotAfter.ToString('yyyy-MM-dd'); atualizado = (Get-Date -Format s); por = $Who })
    $script:PublicUrl = Get-OfficialUrl $Dominio
    $Cache['cert'] = [pscustomobject]@{ dias = $info.dias; vence = $real.NotAfter.ToString('yyyy-MM-dd'); assunto = $info.assunto }
    Write-Audit $Who $Ip 'CERTIFICADO_ALTERADO' "dominio=$Dominio assunto=$($info.assunto) emissor=$($info.emissor) vence=$($real.NotAfter.ToString('yyyy-MM-dd')) thumb=$thumb anterior=$($old[$MainPort])"
    return [ordered]@{ ok = $true; dominio = $Dominio; endereco = $script:PublicUrl; atual = $info; aviso = $aviso
      msg = "Certificado instalado. Acesse por $($script:PublicUrl)." }
  } finally {
    foreach ($x in $tmp) { try { $x.Reset() } catch {} }
  }
}

# dominio salvo pela tela vale como endereco oficial (sobrepoe o -PublicUrl da tarefa agendada)
try { $h0 = Get-HttpsConfig; if ($h0 -and $h0.dominio) { $PublicUrl = Get-OfficialUrl ([string]$h0.dominio) } } catch {}

# ---------------------------------------------------------------- assistente de configuracao
$SetupTokens = @{}   # token -> validade (depois de informar o codigo)

function Find-Chrome {
  return (@(
    (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\chrome.exe' -ErrorAction SilentlyContinue).'(default)'
    "$env:ProgramFiles\Google\Chrome\Application\chrome.exe"
    "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe"
  ) | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1)
}

# ---------------------------------------------------------------- por que a parede nao abre (aviso na pagina)
# Olha a tarefa da parede, se o usuario dela esta logado (explorer.exe dele) e o ultimo start-wall.log.
# Recalcula no maximo a cada 20 s (GetOwner e lento).
$WallDiag = @{ t = [datetime]::MinValue; v = $null }
function Get-WallDiag {
  if (((Get-Date) - $WallDiag.t).TotalSeconds -lt 20) { return $WallDiag.v }
  $d = [ordered]@{ problema = $null; nivel = $null; msg = $null; usuario = $null; logado = $false; ultimaRodada = $null; telas = $null }
  try { $d.usuario = [string](Get-ScheduledTask -TaskName $WallTask -ErrorAction Stop).Principal.UserId } catch {}
  $curto = if ($d.usuario) { ($d.usuario -split '\\')[-1] } else { $null }
  if ($curto) {
    try {
      foreach ($pr in @(Get-CimInstance Win32_Process -Filter "Name='explorer.exe'")) {
        $o = Invoke-CimMethod -InputObject $pr -MethodName GetOwner -ErrorAction SilentlyContinue
        if ($o -and [string]$o.User -ieq $curto) { $d.logado = $true; break }
      }
    } catch {}
  }
  $txt = ''
  $log = Join-Path $Root 'start-wall.log'
  if (Test-Path $log) {
    try {
      $fi = Get-Item $log; $d.ultimaRodada = $fi.LastWriteTime.ToString('s')
      $fs = [IO.File]::Open($log, 'Open', 'Read', 'ReadWrite')
      try { $txt = (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
    } catch {}
  }
  $nTiles = $null
  try { $lay = Read-JsonFile $LayoutFile; if ($lay) { $nTiles = @($lay.tiles).Count } } catch {}
  $d.telas = $nTiles
  if (-not $d.usuario) {
    $d.problema = 'semTarefa'; $d.nivel = 'erro'
    $d.msg = "A tarefa da parede ($WallTask) nao existe, entao nenhuma tela abre. Rode C:\NOC\INSTALAR.cmd -Reinstalar como Administrador e informe o usuario da parede."
  } elseif ($txt -match 'SCRY: SEM CHROME' -or (-not $txt -and -not (Find-Chrome))) {
    $d.problema = 'semChrome'; $d.nivel = 'erro'
    $d.msg = "O Google Chrome nao esta instalado neste PC, entao as telas nao abrem. Instale o Chrome (rodar o comando de instalacao do Scry de novo instala sozinho) e clique em Reabrir tudo."
  } elseif (-not $d.logado) {
    $d.problema = 'semSessao'; $d.nivel = 'erro'
    $d.msg = "O usuario da parede ($($d.usuario)) nao esta logado no Windows. As janelas do Chrome so abrem na sessao dele: entre no Windows com esse usuario (ou ative o logon automatico)."
  } elseif (-not $d.ultimaRodada -or ((Get-Date) - [datetime]$d.ultimaRodada).TotalMinutes -gt 12) {
    $d.problema = 'naoRodou'; $d.nivel = 'erro'
    $d.msg = "A tarefa da parede ($WallTask) nao roda ha mais de 10 minutos. Confira no Agendador de Tarefas e veja C:\NOC\start-wall.log."
  } elseif ($null -ne $nTiles -and [math]::Min($nTiles, $MaxPanels) -ne $PanelCount) {
    $d.problema = 'poucasTelas'; $d.nivel = 'aviso'
    $d.msg = "Os monitores deste PC agora tem espaco para $nTiles painel(is) (antes: $PanelCount). O Scry se ajusta sozinho em ate 5 minutos."
  }
  $WallDiag.t = Get-Date; $WallDiag.v = [pscustomobject]$d
  return $WallDiag.v
}

function Get-SetupInfo {
  $logado = $null; try { $logado = (Get-CimInstance Win32_ComputerSystem).UserName } catch {}
  # contas locais ativas, sem as internas (Convidado -501, DefaultAccount -503, WDAGUtilityAccount -504)
  $locais = @()
  try { $locais = @(Get-LocalUser | Where-Object { $_.Enabled -and $_.SID.Value -notmatch '-(501|503|504)$' } | ForEach-Object { "$env:COMPUTERNAME\$($_.Name)" }) } catch {}
  $ips = @()
  try { $ips = @(Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } | ForEach-Object { $_.IPAddress }) } catch {}
  $telas = $null
  try {
    $lay = Read-JsonFile $LayoutFile
    if ($lay) { $telas = @{ gerado = [string]$lay.gerado; telas = @($lay.telas | ForEach-Object { "$($_.w)x$($_.h)" }); paineis = @($lay.tiles).Count } }
  } catch {}
  $auto = $null
  try {
    $wl = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon' -ErrorAction Stop
    if ([string]$wl.AutoAdminLogon -eq '1' -and $wl.DefaultUserName) { $auto = "$($wl.DefaultDomainName)\$($wl.DefaultUserName)" }
  } catch {}
  $tarefa = $null
  try { $tarefa = (Get-ScheduledTask -TaskName $WallTask -ErrorAction Stop).Principal.UserId } catch {}
  return @{ pc = $env:COMPUTERNAME; ips = $ips; chrome = (Find-Chrome); logado = $logado; usuarios = $locais
            telas = $telas; esperado = $PanelCount; autoLogon = $auto; tarefaParede = $tarefa; versao = $Version }
}

function Initialize-ScryWin {
  if ('ScryWin' -as [type]) { return }
  Add-Type -TypeDefinition @"
using System; using System.Runtime.InteropServices;
public static class ScryWin {
  [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
  static extern bool LogonUser(string user, string domain, string pass, int type, int provider, out IntPtr token);
  [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
  // 0 = senha confere; senao, o codigo de erro do Windows
  public static int CheckLogon(string user, string domain, string pass) {
    IntPtr t;
    if (LogonUser(user, domain, pass, 2, 0, out t)) { CloseHandle(t); return 0; }
    return Marshal.GetLastWin32Error();
  }
  [StructLayout(LayoutKind.Sequential)] struct LSA_UNICODE_STRING { public ushort Length; public ushort MaximumLength; public IntPtr Buffer; }
  [StructLayout(LayoutKind.Sequential)] struct LSA_OBJECT_ATTRIBUTES { public int Length; public IntPtr RootDirectory; public IntPtr ObjectName; public int Attributes; public IntPtr SecurityDescriptor; public IntPtr SecurityQualityOfService; }
  [DllImport("advapi32.dll")] static extern uint LsaOpenPolicy(IntPtr system, ref LSA_OBJECT_ATTRIBUTES attr, int access, out IntPtr handle);
  [DllImport("advapi32.dll")] static extern uint LsaStorePrivateData(IntPtr handle, ref LSA_UNICODE_STRING key, ref LSA_UNICODE_STRING data);
  [DllImport("advapi32.dll")] static extern uint LsaClose(IntPtr handle);
  [DllImport("advapi32.dll")] static extern int LsaNtStatusToWinError(uint status);
  static LSA_UNICODE_STRING Str(string s) {
    LSA_UNICODE_STRING u = new LSA_UNICODE_STRING();
    u.Buffer = Marshal.StringToHGlobalUni(s); u.Length = (ushort)(s.Length * 2); u.MaximumLength = (ushort)(s.Length * 2 + 2);
    return u;
  }
  // Grava um segredo LSA: o mesmo lugar onde o Autologon da Microsoft guarda a senha do logon automatico
  public static int StoreSecret(string key, string value) {
    LSA_OBJECT_ATTRIBUTES a = new LSA_OBJECT_ATTRIBUTES(); a.Length = Marshal.SizeOf(typeof(LSA_OBJECT_ATTRIBUTES));
    IntPtr h; uint st = LsaOpenPolicy(IntPtr.Zero, ref a, 0x000F0FFF, out h);
    if (st != 0) return LsaNtStatusToWinError(st);
    LSA_UNICODE_STRING k = Str(key), d = Str(value);
    try { st = LsaStorePrivateData(h, ref k, ref d); return st == 0 ? 0 : LsaNtStatusToWinError(st); }
    finally { Marshal.FreeHGlobal(k.Buffer); Marshal.FreeHGlobal(d.Buffer); LsaClose(h); }
  }
}
"@
}

# Tarefa da parede: mesma definicao do Install-NocManager.ps1 (Start-Wall.ps1 no logon e a cada 5 min, sem janela)
function Register-WallTask([string]$WallUser) {
  $startWall = Join-Path $Root 'Start-Wall.ps1'
  $vbs = Join-Path $Root 'run-hidden.vbs'
  $cmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File ""$startWall"""
  Set-Content -Path $vbs -Encoding ASCII -Value ("CreateObject(""WScript.Shell"").Run ""{0}"", 0, False" -f ($cmd -replace '"', '""'))
  $aWall  = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument "`"$vbs`""
  $tLogon = New-ScheduledTaskTrigger -AtLogOn -User $WallUser
  $tRep   = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5) -RepetitionDuration (New-TimeSpan -Days 3650)
  $pWall  = New-ScheduledTaskPrincipal -UserId $WallUser -LogonType Interactive -RunLevel Limited
  $sWall  = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable
  Register-ScheduledTask -TaskName $WallTask -Action $aWall -Trigger @($tLogon, $tRep) -Principal $pWall -Settings $sWall -Force | Out-Null
  Set-GrafanaAcl                   # o (novo) usuario da parede precisa ler o grafana.json
}

function Set-AutoLogon([string]$WallUser, [string]$Senha) {
  Initialize-ScryWin
  $dom, $usr = $WallUser -split '\\', 2
  $r = [ScryWin]::StoreSecret('DefaultPassword', $Senha)
  if ($r -ne 0) { throw "Nao consegui gravar a senha do logon automatico (erro $r do Windows)." }
  $wl = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
  Set-ItemProperty -Path $wl -Name AutoAdminLogon -Value '1' -Type String
  Set-ItemProperty -Path $wl -Name DefaultUserName -Value $usr -Type String
  Set-ItemProperty -Path $wl -Name DefaultDomainName -Value $dom -Type String
  # a senha nunca fica em texto puro no registro: so no segredo LSA
  Remove-ItemProperty -Path $wl -Name DefaultPassword -ErrorAction SilentlyContinue
  Remove-ItemProperty -Path $wl -Name AutoLogonCount -ErrorAction SilentlyContinue
}

function Register-Fail([string]$Ip) {
  $f = $Fails[$Ip]
  if (-not $f -or $f.last -lt (Get-Date).AddMinutes(-15)) { $f = @{ count = 0; until = [datetime]::MinValue; last = Get-Date } }
  $f.count++; $f.last = Get-Date
  if ($f.count -ge 5) { $f.until = (Get-Date).AddMinutes(5); $f.count = 0 }
  $Fails[$Ip] = $f
  Start-Sleep -Milliseconds 700
}

function Invoke-SetupRoute($Ctx, [string]$path, [string]$method, [string]$ip) {
  $req = $Ctx.Request
  if ($method -eq 'GET' -and ($path -eq '' -or $path -eq '/index.html' -or $path -eq '/setup.html')) {
    Send-Bytes $Ctx 200 ([IO.File]::ReadAllBytes((Join-Path $WwwDir 'setup.html'))) 'text/html; charset=utf-8'; return
  }
  if ($path -eq '/api/versao' -and $method -eq 'GET') { Send-Json $Ctx 200 @{ versao = $Version; configuracao = $true }; return }
  if ($path -notlike '/api/setup/*') { Send-Json $Ctx 409 @{ erro = 'Configuracao inicial pendente. Abra a pagina inicial do Scry.'; setup = $true }; return }
  if ($method -ne 'GET' -and $req.Headers['X-NOC'] -ne '1') { Send-Json $Ctx 403 @{ erro = 'Requisicao recusada.' }; return }

  $c = $req.Cookies['scry_setup']
  $autorizado = [bool]($c -and $SetupTokens[$c.Value] -and $SetupTokens[$c.Value] -gt (Get-Date))

  if ($path -eq '/api/setup/estado' -and $method -eq 'GET') {
    Send-Json $Ctx 200 @{ pendente = $true; autorizado = $autorizado; pc = $env:COMPUTERNAME; versao = $Version }; return
  }
  if ($path -eq '/api/setup/codigo' -and $method -eq 'POST') {
    $f = $Fails[$ip]
    if ($f -and $f.until -gt (Get-Date)) { Send-Json $Ctx 429 @{ erro = 'Muitas tentativas. Aguarde alguns minutos.' }; return }
    $b = Read-Body $Ctx
    $st = $null; try { $st = Read-JsonFile $SetupFile } catch {}
    $ok = $false
    if ($st -and $st.hash -and ([datetime]$st.expira) -gt (Get-Date)) { $ok = Test-PasswordHash (Format-SetupCode ([string]$b.codigo)) ([string]$st.hash) }
    if (-not $ok) {
      Write-Audit 'assistente' $ip 'SETUP_CODIGO_INVALIDO' ''
      Register-Fail $ip
      Send-Json $Ctx 401 @{ erro = 'Codigo invalido ou vencido. Rode o comando de instalacao de novo para gerar outro.' }; return
    }
    $Fails.Remove($ip)
    $t = New-Token; $SetupTokens[$t] = (Get-Date).AddHours(2)
    $Ctx.Response.Headers.Add('Set-Cookie', "scry_setup=$t; Path=/; HttpOnly; Secure; SameSite=Strict; Max-Age=7200")
    Write-Audit 'assistente' $ip 'SETUP_CODIGO_OK' ''
    Send-Json $Ctx 200 @{ ok = $true }; return
  }
  if (-not $autorizado) { Send-Json $Ctx 401 @{ erro = 'Informe o codigo de instalacao.'; codigo = $true }; return }

  if ($path -eq '/api/setup/info' -and $method -eq 'GET') { Send-Json $Ctx 200 (Get-SetupInfo); return }

  if ($path -eq '/api/setup/grafana' -and $method -eq 'POST') {
    $b = Read-Body $Ctx
    $base = ConvertTo-GrafanaBase ([string]$b.url)
    if (-not $base) { Send-Json $Ctx 400 @{ erro = 'Endereco do Grafana invalido. Exemplo: https://grafana.suaempresa.com' }; return }
    if (-not ([string]$b.usuario).Trim() -or -not [string]$b.senha) { Send-Json $Ctx 400 @{ erro = 'Informe usuario e senha do Grafana.' }; return }
    Send-Json $Ctx 200 (Test-GrafanaLogin $base ([string]$b.usuario).Trim() ([string]$b.senha)); return
  }

  if ($path -eq '/api/setup/concluir' -and $method -eq 'POST') {
    $b = Read-Body $Ctx
    $adm = ([string]$b.admin.usuario).Trim()
    if ($adm -notmatch '^[A-Za-z0-9._-]{3,32}$') { Send-Json $Ctx 400 @{ erro = 'Usuario do Scry invalido (3 a 32: letras, numeros, . _ -).' }; return }
    $err = Test-NewPassword ([string]$b.admin.senha); if ($err) { Send-Json $Ctx 400 @{ erro = $err }; return }
    $wall = ([string]$b.parede.usuario).Trim()
    if (-not $wall) { Send-Json $Ctx 400 @{ erro = 'Informe o usuario do Windows que fica logado na parede.' }; return }
    if ($wall -notlike '*\*') { $wall = "$env:COMPUTERNAME\$wall" }
    try { $null = (New-Object Security.Principal.NTAccount($wall)).Translate([Security.Principal.SecurityIdentifier]) }
    catch { Send-Json $Ctx 400 @{ erro = "Usuario do Windows nao encontrado: $wall" }; return }
    # Grafana (opcional): valida antes de mexer em qualquer coisa
    $gBase = $null; $gUser = ([string]$b.grafana.usuario).Trim(); $gPass = [string]$b.grafana.senha
    if (([string]$b.grafana.url).Trim()) {
      $gBase = ConvertTo-GrafanaBase ([string]$b.grafana.url)
      if (-not $gBase) { Send-Json $Ctx 400 @{ erro = 'Endereco do Grafana invalido. Exemplo: https://grafana.suaempresa.com' }; return }
      if (-not $gUser -or -not $gPass) { Send-Json $Ctx 400 @{ erro = 'Informe usuario e senha do Grafana (ou deixe o endereco vazio).' }; return }
    }
    $auto = [bool]$b.autoLogon.ativar
    if ($auto) {
      Initialize-ScryWin
      $dom, $usr = $wall -split '\\', 2
      $r = [ScryWin]::CheckLogon($usr, $dom, [string]$b.autoLogon.senha)
      if ($r -ne 0) {
        Write-Audit 'assistente' $ip 'SETUP_SENHA_PAREDE_INVALIDA' "usuario=$wall erro=$r"
        Send-Json $Ctx 400 @{ erro = "A senha do usuario $wall nao confere (erro $r do Windows)." }; return
      }
    }
    # parede e logon automatico antes do admin: se algo falhar, o assistente continua disponivel
    try { Register-WallTask $wall } catch { Send-Json $Ctx 500 @{ erro = "Nao consegui criar a tarefa da parede: $($_.Exception.Message)" }; return }
    if ($auto) { try { Set-AutoLogon $wall ([string]$b.autoLogon.senha) } catch { Send-Json $Ctx 500 @{ erro = $_.Exception.Message }; return } }
    if ($gBase) { try { Save-GrafanaConfig $gBase $gUser $gPass "assistente" } catch { Send-Json $Ctx 500 @{ erro = "Nao consegui salvar o login do Grafana: $($_.Exception.Message)" }; return } }
    # admin: a partir daqui o Scry sai do modo de configuracao
    $users = Get-Users
    $users.usuarios = @($users.usuarios | Where-Object { $_.usuario -ne $adm })
    $users.usuarios += [pscustomobject]@{
      usuario = $adm; nome = "Administrador"; papel = "admin"; ativo = $true
      hash = (New-PasswordHash ([string]$b.admin.senha)); criado = (Get-Date -Format s)
    }
    Save-Users $users
    Remove-Item -LiteralPath $SetupFile -Force -ErrorAction SilentlyContinue
    $SetupTokens.Clear()
    $script:SetupPending = $false
    $Ctx.Response.Headers.Add('Set-Cookie', 'scry_setup=; Path=/; HttpOnly; Secure; SameSite=Strict; Max-Age=0')
    Write-Audit 'assistente' $ip 'SETUP_CONCLUIDO' "admin=$adm parede=$wall autoLogon=$auto grafana=$(if ($gBase) { $gBase } else { 'nao' })"
    # se o usuario da parede ja estiver logado, as janelas abrem agora
    & schtasks.exe /Run /TN $WallTask 2>&1 | Out-Null
    $reiniciar = [bool]$b.reiniciar
    if ($reiniciar) { Start-Process -FilePath 'shutdown.exe' -ArgumentList '/r /t 20 /c "Scry: reiniciando para concluir a configuracao"' -WindowStyle Hidden }
    Send-Json $Ctx 200 @{ ok = $true; admin = $adm; parede = $wall; autoLogon = $auto; grafana = $gBase; reiniciando = $reiniciar }; return
  }
  Send-Json $Ctx 404 @{ erro = 'Rota inexistente.' }
}

function Invoke-Route($Ctx) {
  $req    = $Ctx.Request
  $path   = $req.Url.AbsolutePath.TrimEnd('/')
  $method = $req.HttpMethod
  $ip     = $req.RemoteEndPoint.Address.ToString()

  # ---- http:// ou porta antiga: redireciona para o endereco oficial
  if ($req.Url.Scheme -ne 'https' -or $req.Url.Port -ne $MainPort) {
    $base = if ($PublicUrl) { $PublicUrl.TrimEnd('/') } else { "https://$($req.Url.Host)" + $(if ($MainPort -ne 443) { ":$MainPort" } else { '' }) }
    $Ctx.Response.StatusCode = 301
    $Ctx.Response.RedirectLocation = $base + $req.Url.PathAndQuery
    return
  }

  # ---- sem nenhum usuario: assistente de configuracao inicial
  if ($script:SetupPending) {
    if (-not (Test-SetupPending)) { $script:SetupPending = $false }      # admin criado por outro caminho (-NovoAdmin)
    else { Invoke-SetupRoute $Ctx $path $method $ip; return }
  }

  # ---- arquivos estaticos (so a pagina)
  if ($method -eq 'GET' -and ($path -eq '' -or $path -eq '/index.html')) {
    Send-Bytes $Ctx 200 ([IO.File]::ReadAllBytes((Join-Path $WwwDir 'index.html'))) 'text/html; charset=utf-8'
    return
  }
  if ($path -notlike '/api/*') { Send-Json $Ctx 404 @{ erro = 'Nao encontrado' }; return }

  # ---- versao (sem sessao: usada pelo Update/Test e pela tela de login)
  if ($path -eq '/api/versao' -and $method -eq 'GET') { Send-Json $Ctx 200 @{ versao = $Version }; return }
  # ---- saude (sem sessao, so rede interna): monitoracao pelo Zabbix
  if ($path -eq '/api/saude' -and $method -eq 'GET') { Send-Json $Ctx 200 (Get-Health); return }

  # ---- login (unica rota sem sessao)
  if ($path -eq '/api/login' -and $method -eq 'POST') {
    $f = $Fails[$ip]
    if ($f -and $f.until -gt (Get-Date)) { Send-Json $Ctx 429 @{ erro = 'Muitas tentativas. Aguarde alguns minutos.' }; return }
    $b = Read-Body $Ctx
    $login = ([string]$b.usuario).Trim()
    # Usuario local (users.json) vale primeiro; DOMINIO\x, x@dominio ou quem nao e local vai para o AD (se ligado)
    $local = (Get-Users).usuarios | Where-Object { $_.usuario -eq $login } | Select-Object -First 1
    $ad = Get-AdConfig
    $u = $null
    $cad = if ($local -and $local.origem -eq 'ad') { $local } elseif (-not $local -and $login -match '[\\@]') { Find-AdUser $login } else { $null }
    if ($cad) {
      # cadastrado no Scry com origem AD: senha conferida no AD, papel do cadastro
      if (-not $cad.ativo) { $r = @{ ok = $false } }
      elseif (-not ($ad -and $ad.ativo)) { $r = @{ ok = $false; infra = $true; msg = 'O login pelo AD esta desligado (Conta > Login pelo AD).' } }
      else { $r = Invoke-AdLogin $ad $login ([string]$b.senha) ([string]$cad.papel) }
      if ($r.ok) { $u = @{ usuario = $cad.usuario; nome = $(if ($cad.nome -and $cad.nome -ne $cad.usuario) { $cad.nome } else { $r.nome }); papel = $cad.papel; origem = 'ad'; cadastrado = $true } }
      elseif ($r.infra) {
        Write-Audit $login $ip 'LOGIN_AD_ERRO' $r.msg
        Send-Json $Ctx 503 @{ erro = "Nao consegui conferir a senha no AD agora. Tente de novo ou entre com um usuario local. ($($r.msg))" }
        return
      }
    } elseif (($local -and $local.origem -ne 'ad') -or -not ($ad -and $ad.ativo) -or $login -notmatch '\S') {
      if ($local -and $local.ativo -and (Test-PasswordHash ([string]$b.senha) $local.hash)) {
        $u = @{ usuario = $local.usuario; nome = $local.nome; papel = $local.papel; origem = 'local' }
      }
    } else {
      $r = Invoke-AdLogin $ad $login ([string]$b.senha)
      if ($r.ok) { $u = @{ usuario = $r.usuario; nome = $r.nome; papel = $r.papel; origem = 'ad' } }
      elseif ($r.infra) {
        # AD fora do ar ou mal configurado: nao conta como senha errada
        Write-Audit $login $ip 'LOGIN_AD_ERRO' $r.msg
        Write-Diag "LOGIN_AD_ERRO $login $($r.msg)"
        Send-Json $Ctx 503 @{ erro = "Nao consegui falar com o AD agora. Tente de novo ou entre com um usuario local. ($($r.msg))" }
        return
      }
      elseif ($r.negado) {
        Write-Audit $login $ip 'LOGIN_AD_SEM_GRUPO' ("grupos=" + (($r.grupos.Keys | ForEach-Object { "${_}:$($r.grupos[$_])" }) -join ','))
        Send-Json $Ctx 403 @{ erro = $r.msg }
        return
      }
    }
    if (-not $u) {
      # zera o contador se a ultima falha foi ha mais de 15 min
      if (-not $f -or $f.last -lt (Get-Date).AddMinutes(-15)) { $f = @{ count = 0; until = [datetime]::MinValue; last = Get-Date } }
      $f.count++
      $f.last = Get-Date
      if ($f.count -ge 5) { $f.until = (Get-Date).AddMinutes(5); $f.count = 0 }
      $Fails[$ip] = $f
      Write-Audit ([string]$b.usuario) $ip 'LOGIN_FALHOU' ''
      Start-Sleep -Milliseconds 700
      Send-Json $Ctx 401 @{ erro = 'Usuario ou senha invalidos.' }
      return
    }
    $Fails.Remove($ip)
    $token = New-Token
    $Sessions[$token] = @{ usuario = $u.usuario; nome = $u.nome; papel = $u.papel; origem = $u.origem; cadastrado = [bool]$u.cadastrado; exp = (Get-Date).AddHours($SessionHours) }
    $Ctx.Response.Headers.Add('Set-Cookie', "noc_sid=$token; Path=/; HttpOnly; Secure; SameSite=Strict; Max-Age=$($SessionHours * 3600)")
    Write-Audit $u.usuario $ip $(if ($u.origem -eq 'ad') { 'LOGIN_AD' } else { 'LOGIN' }) $(if ($u.origem -eq 'ad') { "papel=$($u.papel) $(if ($u.cadastrado) { 'cadastrado' } else { 'por grupo' })" } else { '' })
    Send-Json $Ctx 200 @{ usuario = $u.usuario; nome = $u.nome; papel = $u.papel; origem = $u.origem }
    return
  }

  # ---- daqui para baixo exige sessao
  $s = Get-Session $Ctx
  if (-not $s) { Send-Json $Ctx 401 @{ erro = 'Sessao expirada. Entre novamente.' }; return }
  # protecao CSRF: toda alteracao precisa do cabecalho que so a nossa pagina envia
  if ($method -ne 'GET' -and $req.Headers['X-NOC'] -ne '1') { Send-Json $Ctx 403 @{ erro = 'Requisicao recusada.' }; return }
  $who = $s.usuario

  if ($path -eq '/api/me' -and $method -eq 'GET') {
    Send-Json $Ctx 200 @{ usuario = $s.usuario; nome = $s.nome; papel = $s.papel; origem = $(if ($s.origem) { $s.origem } else { 'local' }) }; return
  }
  if ($path -eq '/api/logout' -and $method -eq 'POST') {
    $c = $req.Cookies['noc_sid']; if ($c) { $Sessions.Remove($c.Value) }
    $Ctx.Response.Headers.Add('Set-Cookie', 'noc_sid=; Path=/; HttpOnly; Secure; SameSite=Strict; Max-Age=0')
    Write-Audit $who $ip 'LOGOUT' ''
    Send-Json $Ctx 200 @{ ok = $true }; return
  }
  if ($path -eq '/api/me/senha' -and $method -eq 'POST') {
    if ($s.origem -eq 'ad') { Send-Json $Ctx 400 @{ erro = 'Voce entrou com a conta do AD: a senha e trocada no Windows (Ctrl+Alt+Del > Alterar senha).' }; return }
    $b = Read-Body $Ctx
    $users = Get-Users
    $u = $users.usuarios | Where-Object { $_.usuario -eq $who } | Select-Object -First 1
    if (-not $u -or -not (Test-PasswordHash ([string]$b.atual) $u.hash)) { Send-Json $Ctx 400 @{ erro = 'Senha atual incorreta.' }; return }
    $err = Test-NewPassword ([string]$b.nova); if ($err) { Send-Json $Ctx 400 @{ erro = $err }; return }
    $u.hash = New-PasswordHash ([string]$b.nova)
    Save-Users $users
    Write-Audit $who $ip 'SENHA_ALTERADA' 'propria'
    Send-Json $Ctx 200 @{ ok = $true }; return
  }

  # ---- estado e status
  if ($path -eq '/api/estado' -and $method -eq 'GET') {
    $cfgT = $(try { [IO.File]::GetLastWriteTimeUtc($CfgFile).Ticks.ToString() } catch { '' })    # antes de ler: mudou depois, a pagina le de novo
    $o = Get-Config
    $o | Add-Member -NotePropertyName cfgT -NotePropertyValue $cfgT -Force
    $lay = $null; try { $lay = Read-JsonFile $LayoutFile } catch {}
    $o | Add-Member -NotePropertyName layout -NotePropertyValue $lay -Force
    $o | Add-Member -NotePropertyName nPaineis -NotePropertyValue $PanelCount -Force
    $o | Add-Member -NotePropertyName mosaicoSig -NotePropertyValue (Get-MosaicSig $o.mosaico) -Force
    Send-Json $Ctx 200 $o; return
  }
  if ($path -eq '/api/status' -and $method -eq 'GET') {
    $Cache['_visto'] = Get-Date
    $abs = $Cache['absorvidos']; if (-not $abs) { $abs = @{} }
    $vz = $Cache['vazios']; if (-not $vz) { $vz = @{} }
    $des = $Cache['desativados']; if (-not $des) { $des = @{} }
    $st = foreach ($n in 0..($PanelCount - 1)) {
      $c = $Cache["st$n"]
      $ab = if ($abs.ContainsKey($n)) { $abs[$n] } else { $null }
      [pscustomobject]@{
        n         = $n
        online    = [bool]($null -eq $ab -and $c -and $c.online)
        urlAtual  = $(if ($c -and $null -eq $ab) { $c.urlAtual } else { $null })
        imgT      = $(if ($null -eq $ab) { $Cache["imgT$n"] } else { $null })
        pendente  = [bool]($null -eq $ab -and ($Cache["pedido$n"] -or $Cache["recarregar$n"]))
        absorvido = $ab
        vazio     = [bool]($null -eq $ab -and $vz.ContainsKey($n))
        desativado = [bool]$des.ContainsKey($n)
        alerta    = $(if ($null -eq $ab) { $Cache["al$n"] } else { $null })
      }
    }
    Send-Json $Ctx 200 @{ versao = $Version; agora = (Get-Date -Format s); agoraMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
                          paineis = @($st); pc = $Cache['pc']; parede = (Get-WallDiag); pausa = (Get-Pause); mosaicoSig = [string]$Cache['mosaicoSig']
                          cfgT = $(try { [IO.File]::GetLastWriteTimeUtc($CfgFile).Ticks.ToString() } catch { '' }); rodizio = (Get-RotStatus)
                          manut = @{ auto = [bool]$Cache['manut'].auto; proxima = (Get-NextReopen); ultimo = @($Cache['eventos'] | Select-Object -First 1)[0] } }
    return
  }

  # ---- manutencao automatica (ver: todos; alterar: admin)
  if ($path -eq '/api/manutencao') {
    if ($method -eq 'GET') {
      Send-Json $Ctx 200 @{ config = (Get-Config).manutencao; eventos = @($Cache['eventos'] | Where-Object { $_ }); reabertoEm = $Cache['reabertoEm']; proxima = (Get-NextReopen) }; return
    }
    if ($method -eq 'PUT') {
      if (-not (Test-Role $s 'admin')) { Send-Json $Ctx 403 @{ erro = 'Somente administradores.' }; return }
      $b = Read-Body $Ctx
      $min = -1; [void][int]::TryParse([string]$b.congeladoMin, [ref]$min)
      if ($min -lt 0 -or $min -gt 240) { Send-Json $Ctx 400 @{ erro = 'Minutos para considerar congelado: 0 (desliga) a 240.' }; return }
      $hora = ([string]$b.reabrirHora).Trim()
      if ($hora -and $hora -notmatch '^([01]\d|2[0-3]):([0-5]\d)$') { Send-Json $Ctx 400 @{ erro = 'Horario invalido (HH:MM ou vazio para desligar).' }; return }
      $cfg = Get-Config
      $cfg.manutencao = [pscustomobject]@{ autoCorrigir = [bool]$b.autoCorrigir; congeladoMin = $min; reabrirHora = $hora }
      Save-Config $cfg
      Update-ManutCache $cfg
      Write-Audit $who $ip 'MANUTENCAO_ALTERADA' "auto=$([bool]$b.autoCorrigir) congeladoMin=$min reabrirHora=$(if ($hora) { $hora } else { 'desligada' })"
      Send-Json $Ctx 200 @{ ok = $true; msg = 'Manutencao automatica salva.' }; return
    }
  }

  # ---- Grafana: endereco, usuario e senha do login automatico dos paineis (so admin)
  if ($path -eq '/api/grafana' -or $path -eq '/api/grafana/testar') {
    if (-not (Test-Role $s 'admin')) { Send-Json $Ctx 403 @{ erro = 'Somente administradores.' }; return }
    $g = Get-GrafanaConfig
    if ($path -eq '/api/grafana' -and $method -eq 'GET') {
      $r = @{ configurado = [bool]$g; legado = (Test-Path (Join-Path $Root 'grafana.cred')) }
      if ($g) { $r.url = $g.url; $r.usuario = $g.usuario; $r.temSenha = [bool]$g.senha; $r.atualizado = $g.atualizado; $r.por = $g.por }
      Send-Json $Ctx 200 $r; return
    }
    if ($method -eq 'DELETE' -and $path -eq '/api/grafana') {
      Remove-Item -LiteralPath $GrafanaFile -Force -ErrorAction SilentlyContinue
      Write-Audit $who $ip 'GRAFANA_REMOVIDO' ''
      Send-Json $Ctx 200 @{ ok = $true; msg = 'Login do Grafana removido.' }; return
    }
    if ($method -eq 'PUT' -or $method -eq 'POST') {
      $b = Read-Body $Ctx
      $base = ConvertTo-GrafanaBase ([string]$b.url)
      if (-not $base) { Send-Json $Ctx 400 @{ erro = 'Endereco do Grafana invalido. Exemplo: https://grafana.suaempresa.com' }; return }
      $usr = ([string]$b.usuario).Trim()
      if (-not $usr) { Send-Json $Ctx 400 @{ erro = 'Informe o usuario do Grafana.' }; return }
      $senha = [string]$b.senha
      if ($path -eq '/api/grafana/testar' -and $method -eq 'POST') {
        # sem senha nova, testa com a salva, mas so no MESMO endereco (a senha salva nunca vai para outro servidor)
        if (-not $senha) {
          if (-not $g -or -not $g.senha -or $g.url -ne $base) { Send-Json $Ctx 400 @{ erro = 'Informe a senha para testar.' }; return }
          try { $senha = Unprotect-GrafanaSecret ([string]$g.senha) } catch { Send-Json $Ctx 400 @{ erro = 'A senha salva nao pode ser lida. Informe de novo.' }; return }
        }
        Send-Json $Ctx 200 (Test-GrafanaLogin $base $usr $senha); return
      }
      if ($method -eq 'PUT' -and $path -eq '/api/grafana') {
        if (-not $senha -and $g -and $g.url -ne $base) { Send-Json $Ctx 400 @{ erro = 'Trocou o endereco: informe a senha de novo.' }; return }
        try { Save-GrafanaConfig $base $usr $senha $who } catch { Send-Json $Ctx 400 @{ erro = $_.Exception.Message }; return }
        Write-Audit $who $ip 'GRAFANA_ALTERADO' "url=$base usuario=$usr senhaTrocada=$([bool]$senha)"
        Start-WallWatchdog          # a parede refaz o login nos paineis que estiverem na tela de login
        Send-Json $Ctx 200 @{ ok = $true; msg = 'Login do Grafana salvo. Os paineis na tela de login entram em ate 1 minuto.' }; return
      }
    }
  }

  # ---- certificado HTTPS e dominio do Scry (so admin)
  if ($path -eq '/api/certificado') {
    if (-not (Test-Role $s 'admin')) { Send-Json $Ctx 403 @{ erro = 'Somente administradores.' }; return }
    if ($method -eq 'GET') {
      $h = Get-HttpsConfig; $t = Get-SslThumb $MainPort; $c = $null
      if ($t) { $c = Get-Item -LiteralPath "Cert:\LocalMachine\My\$t" -ErrorAction SilentlyContinue }
      Send-Json $Ctx 200 ([ordered]@{
        dominio = $(if ($h) { [string]$h.dominio } else { $null }); endereco = $PublicUrl; porta = $MainPort; portas = @(Get-SslPorts)
        atual = $(if ($c) { Get-CertInfo $c } else { $null }); atualizado = $(if ($h) { $h.atualizado } else { $null }); por = $(if ($h) { $h.por } else { $null })
      }); return
    }
    if ($method -eq 'POST') {
      $b = Read-Body $Ctx 4194304
      $dom = (([string]$b.dominio).Trim().ToLower() -replace '^https?://', '') -replace '[/:].*$', ''
      $tmpIp = $null
      if ($dom -and [Net.IPAddress]::TryParse($dom, [ref]$tmpIp)) { Send-Json $Ctx 400 @{ erro = 'Informe um nome (DNS), nao o IP. Ex.: scry.suaempresa.com' }; return }
      if ($dom -and $dom -notmatch '^(?=.{1,253}$)[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$') { Send-Json $Ctx 400 @{ erro = 'Dominio invalido. Ex.: scry.suaempresa.com' }; return }
      try {
        $bin = { param($v) if ([string]$v) { , [Convert]::FromBase64String([string]$v) } else { $null } }
        $extras = @(); $folha = $null
        if ([string]$b.formato -eq 'pem') {
          $cb = & $bin $b.cert; $kb = & $bin $b.chave
          if (-not $cb -or -not $kb) { Send-Json $Ctx 400 @{ erro = 'Envie o arquivo do certificado e o da chave privada.' }; return }
          $certs = @(Get-CertsFromBytes $cb)
          if (-not $certs.Count) { Send-Json $Ctx 400 @{ erro = 'Nao achei nenhum certificado no arquivo do certificado.' }; return }
          $cd = & $bin $b.cadeia
          if ($cd) { $extras = @(Get-CertsFromBytes $cd) }
          $senha = [guid]::NewGuid().ToString('N')
          $r = New-PfxFromPem $certs $kb $senha
          $pfx = $r.pfx; $folha = $r.folha
          $extras = @(@($certs | Where-Object { $_.Thumbprint -ne $folha }) + $extras)
        } else {
          $pfx = & $bin $b.pfx
          if (-not $pfx) { Send-Json $Ctx 400 @{ erro = 'Envie o arquivo .pfx.' }; return }
          $senha = [string]$b.senha
        }
        $res = Install-ScryCert $pfx $senha $extras $dom $folha $who $ip
      } catch {
        Write-Audit $who $ip 'CERTIFICADO_RECUSADO' "dominio=$dom motivo=$($_.Exception.Message)"
        Send-Json $Ctx 400 @{ erro = $_.Exception.Message }; return
      }
      Send-Json $Ctx 200 $res; return
    }
  }

  # ---- logins de outros sites (BOSS, OpenFlow...): usuario e senha que o Scry preenche sozinho (so admin)
  if ($path -match '^/api/sites(/([a-z0-9]+))?(/(entrar))?$') {
    $sid = $Matches[2]; $sub = $Matches[4]
    if (-not (Test-Role $s 'admin')) { Send-Json $Ctx 403 @{ erro = 'Somente administradores.' }; return }
    $lista = @(Get-Sites)
    if (-not $sid -and $method -eq 'GET') { Send-Json $Ctx 200 @{ sites = @($lista | ForEach-Object { Get-PublicSite $_ }) }; return }
    if (-not $sid -and $method -eq 'POST') {
      $b = Read-Body $Ctx
      $err = Test-SiteInput $b; if ($err) { Send-Json $Ctx 400 @{ erro = $err }; return }
      if (-not [string]$b.senha) { Send-Json $Ctx 400 @{ erro = 'Informe a senha.' }; return }
      $base = ConvertTo-SiteBase ([string]$b.base)
      $so = [int[]]@(Get-SoPaineis $b)
      if ($lista | Where-Object { Test-SiteConflict $_ $base $so }) { Send-Json $Ctx 400 @{ erro = 'Ja existe um login para este endereco (nos mesmos paineis). Para logins diferentes por painel, preencha "So nos paineis".' }; return }
      $item = [pscustomobject]@{ id = ('s' + [guid]::NewGuid().ToString('N').Substring(0, 10)); nome = ([string]$b.nome).Trim(); base = $base
        usuario = ([string]$b.usuario).Trim(); senha = (Protect-SiteSecret ([string]$b.senha)); lembrar = ($b.lembrar -ne $false)
        campoUsuario = ([string]$b.campoUsuario).Trim(); campoSenha = ([string]$b.campoSenha).Trim(); botao = ([string]$b.botao).Trim()
        soPaineis = $so; atualizado = (Get-Date -Format s); por = $who }
      Save-Sites (@($lista) + $item)
      Write-Audit $who $ip 'SITE_LOGIN_ADICIONADO' "nome=$($item.nome) base=$base usuario=$($item.usuario)"
      Send-Json $Ctx 200 @{ ok = $true; id = $item.id; msg = "Login de '$($item.nome)' salvo. Os paineis desse site na tela de login entram em ate 15 s." }; return
    }
    $item = $lista | Where-Object { $_.id -eq $sid } | Select-Object -First 1
    if ($sid -and -not $item) { Send-Json $Ctx 404 @{ erro = 'Login inexistente.' }; return }
    if ($sid -and $sub -eq 'entrar' -and $method -eq 'POST') {
      $Cache['slogReset'] = $sid          # o worker esquece as tentativas desse site e tenta de novo agora
      Write-Audit $who $ip 'SITE_LOGIN_TENTAR' "nome=$($item.nome)"
      Send-Json $Ctx 200 @{ ok = $true; msg = "Tentando entrar em '$($item.nome)' nos paineis que estao na tela de login." }; return
    }
    if ($sid -and -not $sub -and $method -eq 'PUT') {
      $b = Read-Body $Ctx
      $err = Test-SiteInput $b; if ($err) { Send-Json $Ctx 400 @{ erro = $err }; return }
      $base = ConvertTo-SiteBase ([string]$b.base)
      $so = [int[]]@(Get-SoPaineis $b)
      if ($lista | Where-Object { $_.id -ne $sid -and (Test-SiteConflict $_ $base $so) }) { Send-Json $Ctx 400 @{ erro = 'Ja existe um login para este endereco (nos mesmos paineis). Para logins diferentes por painel, preencha "So nos paineis".' }; return }
      # a senha salva nunca vai para outro endereco
      if (-not [string]$b.senha -and $item.base -ne $base) { Send-Json $Ctx 400 @{ erro = 'Trocou o endereco: informe a senha de novo.' }; return }
      $item.nome = ([string]$b.nome).Trim(); $item.base = $base; $item.usuario = ([string]$b.usuario).Trim()
      if ([string]$b.senha) { $item.senha = Protect-SiteSecret ([string]$b.senha) }
      $item.lembrar = ($b.lembrar -ne $false)
      $item.campoUsuario = ([string]$b.campoUsuario).Trim(); $item.campoSenha = ([string]$b.campoSenha).Trim(); $item.botao = ([string]$b.botao).Trim()
      $item | Add-Member -NotePropertyName soPaineis -NotePropertyValue $so -Force
      $item.atualizado = (Get-Date -Format s); $item.por = $who
      Save-Sites $lista
      $Cache['slogReset'] = $sid
      Write-Audit $who $ip 'SITE_LOGIN_ALTERADO' "nome=$($item.nome) base=$base usuario=$($item.usuario) senhaTrocada=$([bool][string]$b.senha)"
      Send-Json $Ctx 200 @{ ok = $true; msg = "Login de '$($item.nome)' salvo." }; return
    }
    if ($sid -and -not $sub -and $method -eq 'DELETE') {
      Save-Sites @($lista | Where-Object { $_.id -ne $sid })
      Write-Audit $who $ip 'SITE_LOGIN_REMOVIDO' "nome=$($item.nome) base=$($item.base)"
      Send-Json $Ctx 200 @{ ok = $true; msg = "Login de '$($item.nome)' removido." }; return
    }
  }

  # ---- parede inteira
  if ($path -match '^/api/parede/(pausar|religar|recarregar|reabrir)$' -and $method -eq 'POST') {
    $acao = $Matches[1]
    if (-not (Test-Role $s 'operador')) { Send-Json $Ctx 403 @{ erro = 'Sem permissao.' }; return }
    switch ($acao) {
      'pausar' {
        $b = Read-Body $Ctx
        $min = 0; [void][int]::TryParse([string]$b.minutos, [ref]$min)
        if ($min -lt 0 -or $min -gt 1440) { Send-Json $Ctx 400 @{ erro = 'Prazo invalido (0 a 1440 minutos).' }; return }
        $p = [pscustomobject]@{ desde = (Get-Date -Format s); ate = $(if ($min -gt 0) { (Get-Date).AddMinutes($min).ToString('s') } else { $null }); por = $who }
        Write-JsonFile $PauseFile $p
        $Cache['pausa'] = $p
        Stop-AllPanels
        $prazo = $(if ($min -gt 0) { "por $min min" } else { 'ate religar' })
        Write-Audit $who $ip 'PAREDE_PAUSADA' $prazo
        Send-Json $Ctx 200 @{ ok = $true; msg = "Parede pausada $prazo." }; return
      }
      'religar' {
        Remove-Item -LiteralPath $PauseFile -Force -ErrorAction SilentlyContinue
        $Cache['pausa'] = $null
        Start-WallWatchdog
        Request-AllShots 25
        Write-Audit $who $ip 'PAREDE_RELIGADA' ''
        Send-Json $Ctx 200 @{ ok = $true; msg = 'Religando a parede (as janelas abrem em alguns segundos).' }; return
      }
      'recarregar' {
        if (Get-Pause) { Send-Json $Ctx 400 @{ erro = 'A parede esta pausada.' }; return }
        $t0 = Get-Date; $vis = Get-VisiblePanels
        for ($i = 0; $i -lt $vis.Count; $i++) { $Cache["recarregar$($vis[$i])"] = $t0.AddMilliseconds(1500 * $i) }
        Write-Audit $who $ip 'PAREDE_RECARREGADA' ''
        Send-Json $Ctx 200 @{ ok = $true; msg = "Recarregando os $($vis.Count) paineis, um a cada 1,5 s." }; return
      }
      'reabrir' {
        if (Get-Pause) { Send-Json $Ctx 400 @{ erro = 'A parede esta pausada.' }; return }
        Stop-AllPanels
        Start-Sleep -Milliseconds 1500
        Start-WallWatchdog
        Request-AllShots 30
        Write-Audit $who $ip 'PAREDE_REABERTA' ''
        Send-Json $Ctx 200 @{ ok = $true; msg = 'Reabrindo todas as janelas (leva ate 1 minuto).' }; return
      }
    }
  }

  # ---- varios paineis de uma vez (trocar posicao, arrastar da biblioteca, desfazer)
  if ($path -eq '/api/paineis/lote' -and $method -eq 'POST') {
    if (-not (Test-Role $s 'operador')) { Send-Json $Ctx 403 @{ erro = 'Sem permissao.' }; return }
    $b = Read-Body $Ctx
    $itens = @($b.paineis)
    if ($itens.Count -lt 1 -or $itens.Count -gt $PanelCount) { Send-Json $Ctx 400 @{ erro = "Informe de 1 a $PanelCount paineis." }; return }
    $cfg = Get-Config
    $abs = Get-AbsorbedMap (Get-Mosaic $cfg)
    foreach ($it in $itens) {
      $nn = -1
      if (-not [int]::TryParse([string]$it.n, [ref]$nn) -or $nn -lt 0 -or $nn -ge $PanelCount) { Send-Json $Ctx 400 @{ erro = 'Painel invalido.' }; return }
      if ($abs.ContainsKey($nn)) { Send-Json $Ctx 400 @{ erro = "O painel $nn esta mesclado ao painel $($abs[$nn]). Use o painel $($abs[$nn]) ou separe o mosaico." }; return }
      if ((Get-Disabled $cfg).ContainsKey($nn)) { Send-Json $Ctx 400 @{ erro = "O painel $nn esta desativado. Reative no Mosaico para usar." }; return }
      $err = Test-PanelInput $it; if ($err) { Send-Json $Ctx 400 @{ erro = "Painel ${nn}: $err" }; return }
    }
    $anteriores = @(); $res = @()
    foreach ($it in $itens) {
      $nn  = [int]$it.n
      $old = Copy-Deep ($cfg.paineis | Where-Object { [int]$_.n -eq $nn } | Select-Object -First 1)
      $new = [pscustomobject]@{ n = $nn; nome = [string]$it.nome; url = [string]$it.url
               zoom = [double]::Parse([string]$it.zoom, [Globalization.CultureInfo]::InvariantCulture) }
      if ($old) { $anteriores += $old }
      $cfg.paineis = @(@($cfg.paineis | Where-Object { [int]$_.n -ne $nn }) + $new | Sort-Object { [int]$_.n })
      $res += "P${nn}: " + (Invoke-PanelApply $new $old)
    }
    Save-Config $cfg
    $motivo = ([string]$b.motivo) -replace '[^A-Za-z0-9 _-]', ''
    Write-Audit $who $ip 'PAINEIS_LOTE' "motivo=$motivo :: $($res -join '; ')"
    Send-Json $Ctx 200 @{ ok = $true; msg = "Parede atualizada ($($itens.Count) painel(is))."; detalhes = $res; anteriores = @($anteriores) }; return
  }

  # ---- biblioteca de dashboards
  if ($path -match '^/api/biblioteca(/([a-z0-9]+))?$') {
    $bid = $Matches[2]
    if (-not (Test-Role $s 'operador')) { Send-Json $Ctx 403 @{ erro = 'Sem permissao.' }; return }
    $cfg = Get-Config
    if (-not $bid -and $method -eq 'POST') {
      $b = Read-Body $Ctx
      $b | Add-Member -NotePropertyName zoom -NotePropertyValue 1 -Force      # so para reaproveitar a validacao
      $err = Test-PanelInput $b; if ($err) { Send-Json $Ctx 400 @{ erro = $err }; return }
      if ($cfg.biblioteca | Where-Object { $_.url -eq [string]$b.url }) { Send-Json $Ctx 400 @{ erro = 'Este link ja esta na biblioteca.' }; return }
      $item = [pscustomobject]@{ id = (New-LibId); nome = [string]$b.nome; url = [string]$b.url }
      $cfg.biblioteca = @($cfg.biblioteca) + $item
      Save-Config $cfg
      Write-Audit $who $ip 'BIBLIOTECA_ADICIONADO' "nome=$($item.nome) url=$($item.url)"
      Send-Json $Ctx 200 @{ ok = $true; id = $item.id; msg = "'$($item.nome)' adicionado a biblioteca." }; return
    }
    $item = $cfg.biblioteca | Where-Object { $_.id -eq $bid } | Select-Object -First 1
    if ($bid -and -not $item) { Send-Json $Ctx 404 @{ erro = 'Item inexistente.' }; return }
    if ($bid -and $method -eq 'PUT') {
      $b = Read-Body $Ctx
      $b | Add-Member -NotePropertyName zoom -NotePropertyValue 1 -Force
      $err = Test-PanelInput $b; if ($err) { Send-Json $Ctx 400 @{ erro = $err }; return }
      $item.nome = [string]$b.nome; $item.url = [string]$b.url
      Save-Config $cfg
      Write-Audit $who $ip 'BIBLIOTECA_ALTERADO' "id=$bid nome=$($item.nome)"
      Send-Json $Ctx 200 @{ ok = $true; msg = "'$($item.nome)' salvo." }; return
    }
    if ($bid -and $method -eq 'DELETE') {
      $cfg.biblioteca = @($cfg.biblioteca | Where-Object { $_.id -ne $bid })
      Save-Config $cfg
      Write-Audit $who $ip 'BIBLIOTECA_REMOVIDO' "id=$bid nome=$($item.nome)"
      Send-Json $Ctx 200 @{ ok = $true; msg = "'$($item.nome)' removido da biblioteca." }; return
    }
  }

  # ---- paineis
  if ($path -match '^/api/paineis/(\d{1,2})(/(recarregar|reabrir|print|desativar|reativar))?$') {
    $n = [int]$Matches[1]; $acao = $Matches[3]
    if ($n -ge $PanelCount) { Send-Json $Ctx 404 @{ erro = 'Painel inexistente.' }; return }

    if ($acao -eq 'print' -and $method -eq 'GET') {
      $Cache['_visto'] = Get-Date
      $img = $Cache["img$n"]
      if (-not $img) { Send-Json $Ctx 404 @{ erro = 'Miniatura indisponivel (painel offline ou carregando).' }; return }
      Send-Bytes $Ctx 200 $img 'image/jpeg'; return
    }
    if (-not (Test-Role $s 'operador')) { Send-Json $Ctx 403 @{ erro = 'Sem permissao.' }; return }
    $absP = $Cache['absorvidos']
    if ($absP -and $absP.ContainsKey($n)) { Send-Json $Ctx 400 @{ erro = "O painel $n esta mesclado ao painel $($absP[$n]). Use o painel $($absP[$n]) ou separe o mosaico." }; return }

    # desativar/reativar (somente admin): bloco que nao existe na parede fisica some da grade e nunca abre
    if ($acao -in @('desativar', 'reativar') -and $method -eq 'POST') {
      if (-not (Test-Role $s 'admin')) { Send-Json $Ctx 403 @{ erro = 'Somente administradores desativam ou reativam paineis.' }; return }
      $cfg = Get-Config
      $des = Get-Disabled $cfg
      if ($acao -eq 'desativar') {
        if (@(Get-Mosaic $cfg | Where-Object { [int]$_.n -eq $n }).Count) { Send-Json $Ctx 400 @{ erro = "O painel $n esta mesclado com outros. Separe o mosaico antes." }; return }
        $des[$n] = $true
      } else { $des.Remove($n) }
      $lista = @($des.Keys | ForEach-Object { [int]$_ } | Sort-Object)
      if ($cfg.PSObject.Properties['desativados']) { $cfg.desativados = $lista } else { $cfg | Add-Member -NotePropertyName desativados -NotePropertyValue $lista }
      Save-Config $cfg
      Start-WallWatchdog          # fecha (ou reabre) a janela deste painel
      Write-Audit $who $ip $(if ($acao -eq 'desativar') { 'PAINEL_DESATIVADO' } else { 'PAINEL_REATIVADO' }) "n=$n"
      Send-Json $Ctx 200 @{ ok = $true; msg = $(if ($acao -eq 'desativar') { "Painel $n desativado: some da grade e nao abre mais." } else { "Painel $n reativado." }) }; return
    }
    if ((Get-Disabled (Get-Config)).ContainsKey($n) -and $method -ne 'GET') { Send-Json $Ctx 400 @{ erro = "O painel $n esta desativado. Reative no Mosaico para usar." }; return }

    if ($acao -eq 'recarregar' -and $method -eq 'POST') {
      $ok = Invoke-PanelReload $n
      Write-Audit $who $ip 'PAINEL_RECARREGADO' "n=$n"
      Send-Json $Ctx 200 @{ ok = $ok; msg = $(if ($ok) { 'Recarregado.' } else { 'Painel offline.' }) }; return
    }
    if ($acao -eq 'reabrir' -and $method -eq 'POST') {
      if (Get-Pause) { Send-Json $Ctx 400 @{ erro = 'A parede esta pausada.' }; return }
      Invoke-PanelReopen $n
      Write-Audit $who $ip 'PAINEL_REABERTO' "n=$n"
      Send-Json $Ctx 200 @{ ok = $true; msg = 'Janela sendo reaberta (alguns segundos).' }; return
    }
    if (-not $acao -and $method -eq 'PUT') {
      $b = Read-Body $Ctx
      $err = Test-PanelInput $b; if ($err) { Send-Json $Ctx 400 @{ erro = $err }; return }
      $cfg = Get-Config
      $old = Copy-Deep ($cfg.paineis | Where-Object { [int]$_.n -eq $n } | Select-Object -First 1)
      $new = [pscustomobject]@{ n = $n; nome = [string]$b.nome; url = [string]$b.url
               zoom = [double]::Parse([string]$b.zoom, [Globalization.CultureInfo]::InvariantCulture) }
      $cfg.paineis = @(@($cfg.paineis | Where-Object { [int]$_.n -ne $n }) + $new | Sort-Object { [int]$_.n })
      Save-Config $cfg
      $r = Invoke-PanelApply $new $old
      Write-Audit $who $ip 'PAINEL_ALTERADO' "n=$n nome=$($new.nome) zoom=$($new.zoom) url=$($new.url) [$r]"
      Send-Json $Ctx 200 @{ ok = $true; msg = "Painel $n salvo: $r."; anteriores = @($old) }; return
    }
  }

  # ---- mosaico (somente admin): mesclar paineis num retangulo ou separar
  if ($path -match '^/api/mosaico/(mesclar|separar)$' -and $method -eq 'POST') {
    $acao = $Matches[1]
    if (-not (Test-Role $s 'admin')) { Send-Json $Ctx 403 @{ erro = 'Somente administradores mesclam ou separam paineis.' }; return }
    $b = Read-Body $Ctx
    $cfg = Get-Config; $tiles = Get-Tiles; $mos = @(Get-Mosaic $cfg)
    if ($acao -eq 'mesclar') {
      $sel = @()
      foreach ($x in @($b.paineis)) {
        $v = -1
        if (-not [int]::TryParse([string]$x, [ref]$v) -or $v -lt 0 -or $v -ge $PanelCount) { Send-Json $Ctx 400 @{ erro = 'Painel invalido.' }; return }
        $sel += $v
      }
      $r = Resolve-MergeArea $tiles $mos ([int[]]$sel) ([string]$b.escala)
      if ($r.erro) { Send-Json $Ctx 400 @{ erro = $r.erro }; return }
      $area = $r.area
      $desM = Get-Disabled $cfg
      $dm = @($area.paineis | Where-Object { $desM.ContainsKey([int]$_) })
      if ($dm.Count) { Send-Json $Ctx 400 @{ erro = "O painel $($dm -join ', ') esta desativado. Reative antes de mesclar." }; return }
      $novo = @(foreach ($a in $mos) {
        $sobrepoe = $false
        foreach ($p in @($a.paineis)) { if ($area.paineis -contains [int]$p) { $sobrepoe = $true } }
        if (-not $sobrepoe) { $a }
      }) + $area
      $undo = New-UndoSnapshot $cfg 'admin'
      $res = Set-WallState $cfg $cfg.paineis $novo
      $lbl = Get-AreaLabel $tiles $area
      Write-Audit $who $ip 'MOSAICO_MESCLADO' "n=$($area.n) paineis=$($area.paineis -join ',') ($lbl) escala=$($area.escala) :: $($res.detalhes -join '; ')"
      Send-Json $Ctx 200 @{ ok = $true; msg = "Paineis $($area.paineis -join ', ') mesclados no painel $($area.n) ($lbl)."; n = $area.n; afetados = $res.afetados; desfazer = $undo }; return
    }
    $n = -1
    if (-not [int]::TryParse([string]$b.n, [ref]$n)) { Send-Json $Ctx 400 @{ erro = 'Painel invalido.' }; return }
    $area = $mos | Where-Object { [int]$_.n -eq $n } | Select-Object -First 1
    if (-not $area) { Send-Json $Ctx 400 @{ erro = "O painel $n nao esta mesclado." }; return }
    $undo = New-UndoSnapshot $cfg 'admin'
    $res = Set-WallState $cfg $cfg.paineis @($mos | Where-Object { [int]$_.n -ne $n })
    Write-Audit $who $ip 'MOSAICO_SEPARADO' "n=$n paineis=$(@($area.paineis) -join ',') :: $($res.detalhes -join '; ')"
    Send-Json $Ctx 200 @{ ok = $true; msg = "Painel $n separado: $(@($area.paineis) -join ', ') voltam a ser independentes."; afetados = $res.afetados; desfazer = $undo }; return
  }

  # ---- desfazer (estado guardado pelo servidor antes de mesclar/separar/aplicar cenario)
  if ($path -match '^/api/desfazer/([a-f0-9]{20})$' -and $method -eq 'POST') {
    $undoId = $Matches[1]
    $snap = $UndoSnaps[$undoId]
    if (-not $snap -or $snap.exp -lt (Get-Date)) { Send-Json $Ctx 400 @{ erro = 'Nao da mais para desfazer (expirou ou o gerenciador reiniciou).' }; return }
    if (-not (Test-Role $s $snap.papel)) { Send-Json $Ctx 403 @{ erro = 'Sem permissao para desfazer esta acao.' }; return }
    $cfg = Get-Config
    $tm = Test-Mosaic (Get-Tiles) $snap.mosaico
    if ($tm.erro) { Send-Json $Ctx 400 @{ erro = "Nao da para desfazer: $($tm.erro)" }; return }
    $UndoSnaps.Remove($undoId)
    $cfg.cenarioAtivo = $snap.cenarioAtivo
    $res = Set-WallState $cfg $snap.paineis @($tm.mosaico)
    Write-Audit $who $ip 'DESFEITO' ($res.detalhes -join '; ')
    Send-Json $Ctx 200 @{ ok = $true; msg = 'Alteracao desfeita.'; afetados = $res.afetados; detalhes = $res.detalhes }; return
  }

  # ---- cenarios
  if ($path -eq '/api/cenarios' -and $method -eq 'POST') {
    if (-not (Test-Role $s 'operador')) { Send-Json $Ctx 403 @{ erro = 'Sem permissao.' }; return }
    $b = Read-Body $Ctx
    if (-not $b.nome -or $b.nome.Length -gt 40) { Send-Json $Ctx 400 @{ erro = 'Nome do cenario obrigatorio (ate 40).' }; return }
    $cfg = Get-Config
    $id = ($b.nome.ToLower() -replace '[^a-z0-9]+', '-').Trim('-')
    if (-not $id) { $id = 'cenario' }
    $base = $id; $i = 2
    while ($cfg.cenarios | Where-Object { $_.id -eq $id }) { $id = "$base-$i"; $i++ }
    if ($b.copiarDe) {
      # duplicar: copia outro cenario (a parede nao muda); depois e so aplicar, trocar os dashboards e salvar
      $orig = $cfg.cenarios | Where-Object { $_.id -eq [string]$b.copiarDe } | Select-Object -First 1
      if (-not $orig) { Send-Json $Ctx 404 @{ erro = 'Cenario de origem inexistente.' }; return }
      $mo = @(); if ($orig.PSObject.Properties['mosaico']) { $mo = @(Copy-Deep @($orig.mosaico | Where-Object { $_ })) }
      $cfg.cenarios = @($cfg.cenarios) + [pscustomobject]@{ id = $id; nome = [string]$b.nome; paineis = @(Copy-Deep @($orig.paineis)); mosaico = $mo }
      Save-Config $cfg
      Write-Audit $who $ip 'CENARIO_DUPLICADO' "id=$id nome=$($b.nome) de=$($orig.id)"
      Send-Json $Ctx 200 @{ ok = $true; id = $id; msg = "Cenario '$($b.nome)' criado como copia de '$($orig.nome)'. A parede nao mudou." }; return
    }
    $cfg.cenarios = @($cfg.cenarios) + [pscustomobject]@{ id = $id; nome = [string]$b.nome; paineis = @(Copy-Deep $cfg.paineis); mosaico = @(Copy-Deep @(Get-Mosaic $cfg)) }
    $cfg.cenarioAtivo = $id
    Save-Config $cfg
    Write-Audit $who $ip 'CENARIO_CRIADO' "id=$id nome=$($b.nome)"
    Send-Json $Ctx 200 @{ ok = $true; id = $id; msg = "Cenario '$($b.nome)' criado com a parede atual." }; return
  }
  if ($path -match '^/api/cenarios/([a-z0-9-]+)(/aplicar)?$') {
    $id = $Matches[1]; $aplicar = [bool]$Matches[2]
    if (-not (Test-Role $s 'operador')) { Send-Json $Ctx 403 @{ erro = 'Sem permissao.' }; return }
    $cfg = Get-Config
    $cen = $cfg.cenarios | Where-Object { $_.id -eq $id } | Select-Object -First 1
    if (-not $cen) { Send-Json $Ctx 404 @{ erro = 'Cenario inexistente.' }; return }

    if ($aplicar -and $method -eq 'POST') {
      $anteriores = @(Copy-Deep $cfg.paineis)
      $undo = New-UndoSnapshot $cfg 'operador'
      $r = Invoke-ScenarioApply $cfg $cen
      # rodizio ligado: o tempo recomeca a contar a partir deste cenario
      Reset-Rotation; $Rot.ultimaTroca = Get-Date
      Write-Audit $who $ip 'CENARIO_APLICADO' "id=$id :: $($r.detalhes -join '; ')$($r.aviso)"
      Send-Json $Ctx 200 @{ ok = $true; msg = "Cenario '$($cen.nome)' aplicado.$($r.aviso)"; detalhes = $r.detalhes; afetados = $r.afetados; anteriores = $anteriores; desfazer = $undo }; return
    }
    if (-not $aplicar -and $method -eq 'PUT') {
      $b = Read-Body $Ctx
      if ($b.nome) {
        if ($b.nome.Length -gt 40) { Send-Json $Ctx 400 @{ erro = 'Nome ate 40 caracteres.' }; return }
        $cen.nome = [string]$b.nome
      }
      if ($b.salvarAtual) {
        $cen.paineis = @(Copy-Deep $cfg.paineis)
        $cen | Add-Member -NotePropertyName mosaico -NotePropertyValue @(Copy-Deep @(Get-Mosaic $cfg)) -Force
        $cfg.cenarioAtivo = $id
      }
      # editor de cenarios: grava paineis e/ou mosaico do cenario SEM mexer na parede
      $det = ''
      if (-not $b.salvarAtual -and $b.PSObject.Properties['paineis']) {
        $lista = @(); $vistos = @{}
        foreach ($x in @($b.paineis)) {
          if (-not $x) { continue }
          $pn = -1
          if (-not [int]::TryParse([string]$x.n, [ref]$pn) -or $pn -lt 0 -or $pn -ge $PanelCount) { Send-Json $Ctx 400 @{ erro = "Painel '$($x.n)' invalido." }; return }
          if ($vistos.ContainsKey($pn)) { Send-Json $Ctx 400 @{ erro = "Painel $pn repetido." }; return }
          $err = Test-PanelInput $x; if ($err) { Send-Json $Ctx 400 @{ erro = "Painel ${pn}: $err" }; return }
          $vistos[$pn] = 1
          $lista += [pscustomobject]@{ n = $pn; nome = [string]$x.nome; url = [string]$x.url
                      zoom = [double]::Parse([string]$x.zoom, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture) }
        }
        $cen.paineis = @($lista | Sort-Object { [int]$_.n })
        $det += " paineis=$($lista.Count)"
      }
      if (-not $b.salvarAtual -and $b.PSObject.Properties['mosaico']) {
        $moAntes = @(); if ($cen.PSObject.Properties['mosaico']) { $moAntes = @($cen.mosaico | Where-Object { $_ }) }
        $moNovo = @($b.mosaico | Where-Object { $_ })
        if ((Get-MosaicSigUi $moNovo) -ne (Get-MosaicSigUi $moAntes)) {
          # mesclar/separar e coisa de admin, tambem dentro do cenario (copiar o mosaico que ja esta na parede pode)
          if (-not (Test-Role $s 'admin') -and (Get-MosaicSigUi $moNovo) -ne (Get-MosaicSigUi (Get-Mosaic $cfg))) { Send-Json $Ctx 403 @{ erro = 'Somente administradores mudam o mosaico de um cenario.' }; return }
          $tm = Test-Mosaic (Get-Tiles) $moNovo
          if ($tm.erro) { Send-Json $Ctx 400 @{ erro = "Mosaico invalido: $($tm.erro)" }; return }
          $desM = Get-Disabled $cfg
          foreach ($a in @($tm.mosaico)) {
            $dm = @($a.paineis | Where-Object { $desM.ContainsKey([int]$_) })
            if ($dm.Count) { Send-Json $Ctx 400 @{ erro = "O painel $($dm -join ', ') esta desativado e nao pode entrar no mosaico." }; return }
          }
          $cen | Add-Member -NotePropertyName mosaico -NotePropertyValue @($tm.mosaico) -Force
          $det += " mosaico=$(Get-MosaicSigUi @($tm.mosaico))"
        }
      }
      Save-Config $cfg
      Write-Audit $who $ip 'CENARIO_ALTERADO' "id=$id nome=$($cen.nome) salvarAtual=$([bool]$b.salvarAtual)$det"
      Send-Json $Ctx 200 @{ ok = $true; msg = "Cenario '$($cen.nome)' salvo." }; return
    }
    if (-not $aplicar -and $method -eq 'DELETE') {
      if (@($cfg.cenarios).Count -le 1) { Send-Json $Ctx 400 @{ erro = 'Precisa existir pelo menos um cenario.' }; return }
      $cfg.cenarios = @($cfg.cenarios | Where-Object { $_.id -ne $id })
      if ($cfg.cenarioAtivo -eq $id) { $cfg.cenarioAtivo = $null }
      $cfg.rodizio.itens = @($cfg.rodizio.itens | Where-Object { $_.id -ne $id })
      if ([string]$cfg.rodizio.agenda.foraCenario -eq $id) { $cfg.rodizio.agenda.foraCenario = '' }
      Save-Config $cfg
      Write-Audit $who $ip 'CENARIO_EXCLUIDO' "id=$id nome=$($cen.nome)"
      Send-Json $Ctx 200 @{ ok = $true; msg = "Cenario '$($cen.nome)' excluido." }; return
    }
  }

  # ---- rodizio de cenarios (ver: todos; alterar e controlar: operador)
  if ($path -match '^/api/rodizio(/(pausar|continuar|proximo))?$') {
    $acao = $Matches[2]
    if (-not $acao -and $method -eq 'GET') {
      $cfg = Get-Config
      $verm = @(foreach ($n in (Get-VisiblePanels)) { $r = $Cache["red$n"]; if ($r) { [pscustomobject]@{ n = $n; pct = $r.pct; t = $r.t.ToString('s'); atual = [bool]($r.t -ge $Rot.ultimaTroca.AddSeconds(15)) } } })
      Send-Json $Ctx 200 @{ config = $cfg.rodizio; status = (Get-RotStatus); cenarios = @($cfg.cenarios | ForEach-Object { [pscustomobject]@{ id = $_.id; nome = $_.nome } })
                            vermelho = $verm; historico = @($Rot.hist); pausa = [bool](Get-Pause) }; return
    }
    if (-not (Test-Role $s 'operador')) { Send-Json $Ctx 403 @{ erro = 'Sem permissao.' }; return }
    $cfg = Get-Config
    if (-not $acao -and $method -eq 'PUT') {
      $b = Read-Body $Ctx
      $nomes = @{}; foreach ($c in $cfg.cenarios) { $nomes[[string]$c.id] = [string]$c.nome }
      $padrao = 0; [void][int]::TryParse([string]$b.padraoSeg, [ref]$padrao)
      if ($padrao -lt 30 -or $padrao -gt 86400) { Send-Json $Ctx 400 @{ erro = 'Tempo padrao: de 30 segundos a 24 horas.' }; return }
      $itens = @(); $vistos = @{}
      foreach ($it in @($b.itens)) {
        $iid = [string]$it.id
        if (-not $nomes.ContainsKey($iid)) { Send-Json $Ctx 400 @{ erro = "Cenario '$iid' inexistente." }; return }
        if ($vistos.ContainsKey($iid)) { continue }
        $vistos[$iid] = 1
        $sg = 0; [void][int]::TryParse([string]$it.seg, [ref]$sg)
        if ($sg -ne 0 -and ($sg -lt 30 -or $sg -gt 86400)) { Send-Json $Ctx 400 @{ erro = "Tempo de '$($nomes[$iid])': de 30 segundos a 24 horas (ou vazio para usar o padrao)." }; return }
        $itens += [pscustomobject]@{ id = $iid; seg = $sg }
      }
      if ($b.ativo -and -not $itens.Count) { Send-Json $Ctx 400 @{ erro = 'Escolha pelo menos um cenario para o rodizio.' }; return }
      $pct = 0.0
      if (-not [double]::TryParse([string]$b.vermelhoPct, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$pct) -or $pct -lt 0.5 -or $pct -gt 50) { Send-Json $Ctx 400 @{ erro = 'Limite de vermelho: de 0,5% a 50%.' }; return }
      $maxMin = -1; [void][int]::TryParse([string]$b.segurarMaxMin, [ref]$maxMin)
      if ($maxMin -lt 0 -or $maxMin -gt 1440) { Send-Json $Ctx 400 @{ erro = 'Tempo maximo segurando: 0 (sem limite) a 1440 minutos.' }; return }
      $ag = $b.agenda
      $agIni = ([string]$ag.inicio).Trim(); $agFim = ([string]$ag.fim).Trim()
      foreach ($h in $agIni, $agFim) { if ($h -notmatch '^([01]\d|2[0-3]):([0-5]\d)$') { Send-Json $Ctx 400 @{ erro = 'Horario da agenda invalido (HH:MM).' }; return } }
      $dias = @(foreach ($d in @($ag.dias)) { $dv = -1; if ([int]::TryParse([string]$d, [ref]$dv) -and $dv -ge 0 -and $dv -le 6) { $dv } }) | Sort-Object -Unique
      if ($ag.ativo -and -not @($dias).Count) { Send-Json $Ctx 400 @{ erro = 'Escolha pelo menos um dia da semana na agenda.' }; return }
      $fora = [string]$ag.foraCenario
      if ($fora -and -not $nomes.ContainsKey($fora)) { Send-Json $Ctx 400 @{ erro = 'Cenario de fora do horario inexistente.' }; return }
      $cfg.rodizio = [pscustomobject]@{
        ativo = [bool]$b.ativo; pausado = [bool]$cfg.rodizio.pausado; padraoSeg = $padrao; itens = @($itens); preCarregar = [bool]$b.preCarregar
        segurarVermelho = [bool]$b.segurarVermelho; vermelhoPct = $pct; segurarMaxMin = $maxMin
        agenda = [pscustomobject]@{ ativo = [bool]$ag.ativo; inicio = $agIni; fim = $agFim; dias = @($dias); foraCenario = $fora }
      }
      if (-not $b.ativo) { $cfg.rodizio.pausado = $false }
      Save-Config $cfg
      Reset-Rotation; $Rot.fase = 'novo'
      Write-Audit $who $ip 'RODIZIO_ALTERADO' ("ativo=$([bool]$b.ativo) cenarios=$(@($itens | ForEach-Object { "$($_.id):$($_.seg)" }) -join ',') padraoSeg=$padrao " +
        "preCarregar=$([bool]$b.preCarregar) segurarVermelho=$([bool]$b.segurarVermelho)/$pct%/${maxMin}min agenda=$(if ($ag.ativo) { "$agIni-$agFim dias=$(@($dias) -join '') fora=$fora" } else { 'nao' })")
      Send-Json $Ctx 200 @{ ok = $true; msg = $(if ($b.ativo) { "Rodizio ligado com $($itens.Count) cenario(s)." } else { 'Rodizio desligado.' }) }; return
    }
    if ($acao -and $method -eq 'POST') {
      if (-not $cfg.rodizio.ativo) { Send-Json $Ctx 400 @{ erro = 'O rodizio esta desligado.' }; return }
      if ($acao -eq 'proximo') {
        if (Get-Pause) { Send-Json $Ctx 400 @{ erro = 'A parede esta pausada.' }; return }
        $nx = Get-RotNext $script:RotCfg
        if (-not $nx) { Send-Json $Ctx 400 @{ erro = 'Nenhum cenario no rodizio.' }; return }
        $r = Invoke-RotSwitch $nx $who
        if (-not $r) { Send-Json $Ctx 400 @{ erro = "Nao consegui trocar: $($Rot.erro)" }; return }
        Write-Audit $who $ip 'RODIZIO_PROXIMO' "id=$nx"
        Send-Json $Ctx 200 @{ ok = $true; msg = "Trocando para '$($script:RotCfg.nomes[$nx])'.$($r.aviso)"; afetados = $r.afetados }; return
      }
      $cfg.rodizio.pausado = ($acao -eq 'pausar')
      Save-Config $cfg
      Reset-Rotation
      Write-Audit $who $ip $(if ($acao -eq 'pausar') { 'RODIZIO_PAUSADO' } else { 'RODIZIO_CONTINUADO' }) ''
      Send-Json $Ctx 200 @{ ok = $true; msg = $(if ($acao -eq 'pausar') { 'Rodizio pausado: a parede fica no cenario atual.' } else { 'Rodizio continuando.' }) }; return
    }
  }

  # ---- login pelo AD: configuracao e teste (so admin)
  if ($path -eq '/api/ad' -or $path -eq '/api/ad/testar') {
    if (-not (Test-Role $s 'admin')) { Send-Json $Ctx 403 @{ erro = 'Somente administradores.' }; return }
    if ($path -eq '/api/ad' -and $method -eq 'GET') {
      $r = Get-PublicAd (Get-AdConfig)
      $r.sessoes = @($Sessions.Values | Where-Object { $_.origem -eq 'ad' -and $_.exp -gt (Get-Date) } | ForEach-Object { "$($_.usuario) ($($_.papel))" } | Sort-Object -Unique)
      Send-Json $Ctx 200 $r; return
    }
    if ($path -eq '/api/ad' -and $method -eq 'DELETE') {
      Remove-Item -LiteralPath $AdFile -Force -ErrorAction SilentlyContinue
      Remove-AdSessions
      Write-Audit $who $ip 'AD_REMOVIDO' ''
      Send-Json $Ctx 200 @{ ok = $true; msg = 'Login pelo AD removido. Quem entrou pelo AD saiu.' }; return
    }
    if ($method -eq 'PUT' -or $method -eq 'POST') {
      $b = Read-Body $Ctx
      $a = ConvertTo-AdConfig $b (Get-AdConfig) -Teste:($path -eq '/api/ad/testar')
      if ($a -is [string]) { Send-Json $Ctx 400 @{ erro = $a }; return }
      if ($path -eq '/api/ad/testar' -and $method -eq 'POST') {
        $tu = ([string]$b.teste.usuario).Trim()
        if ($tu -and -not [string]$b.teste.senha) { Send-Json $Ctx 400 @{ erro = 'Informe a senha do usuario de teste (ou deixe o usuario em branco para testar so a conexao).' }; return }
        $cadT = if ($tu) { Find-AdUser $tu } else { $null }
        $r = Invoke-AdLogin $a $tu ([string]$b.teste.senha) $(if ($cadT -and $cadT.ativo) { [string]$cadT.papel } else { '' })
        if ($r.negado) { $r.msg = "A senha conferiu, mas a conta nao esta em nenhum grupo configurado (entraria negada)." }
        Write-Audit $who $ip 'AD_TESTE' "usuario=$tu ok=$([bool]$r.ok) servidor=$($r.servidor)"
        Send-Json $Ctx 200 @{ ok = [bool]$r.ok; msg = $r.msg; papel = $r.papel; nome = $r.nome; grupos = $r.grupos; servidor = $r.servidor }; return
      }
      if ($path -eq '/api/ad' -and $method -eq 'PUT') {
        $a | Add-Member -NotePropertyName atualizado -NotePropertyValue (Get-Date -Format s) -Force
        $a | Add-Member -NotePropertyName por -NotePropertyValue $who -Force
        Write-JsonFile $AdFile $a
        Remove-AdSessions          # quem entrou pelo AD entra de novo com as regras novas
        Write-Audit $who $ip 'AD_ALTERADO' ("ativo=$($a.ativo) servidores=$($a.servidores) seguranca=$($a.seguranca) verificarCert=$($a.verificarCert) dominio=$($a.dominio) base=$($a.baseDN) contaServico=$($a.contaServico) " +
          "admin=$($a.grupos.admin -replace "`n", '|') operador=$($a.grupos.operador -replace "`n", '|') visualizador=$($a.grupos.visualizador -replace "`n", '|') foraGrupos=$($a.foraGrupos)")
        Send-Json $Ctx 200 @{ ok = $true; msg = $(if ($a.ativo) { 'Login pelo AD salvo e ligado.' } else { 'Configuracao do AD salva (login pelo AD desligado).' }) }; return
      }
    }
  }

  # ---- usuarios (admin)
  if ($path -like '/api/usuarios*' -or $path -eq '/api/auditoria') {
    if (-not (Test-Role $s 'admin')) { Send-Json $Ctx 403 @{ erro = 'Somente administradores.' }; return }
  }
  if ($path -eq '/api/auditoria' -and $method -eq 'GET') {
    # [IO.File] em vez de Get-Content: as strings do Get-Content carregam PSDrive/PSProvider e o
    # ConvertTo-Json -Depth 20 serializava esse grafo inteiro (GBs de RAM e CPU travada).
    [string[]]$lines = @()
    if (Test-Path $AuditFile) {
      $lines = @([IO.File]::ReadAllLines($AuditFile, [Text.Encoding]::UTF8) | Select-Object -Last 300)
    }
    [array]::Reverse($lines)
    Send-Json $Ctx 200 @($lines); return
  }
  if ($path -eq '/api/usuarios' -and $method -eq 'GET') {
    Send-Json $Ctx 200 @((Get-Users).usuarios | ForEach-Object { Get-PublicUser $_ }); return
  }
  if ($path -eq '/api/usuarios' -and $method -eq 'POST') {
    $b = Read-Body $Ctx
    if ([string]$b.usuario -notmatch '^[A-Za-z0-9._-]{3,32}$') { Send-Json $Ctx 400 @{ erro = 'Usuario invalido (3-32: letras, numeros, . _ -).' }; return }
    if (-not $RoleRank.ContainsKey([string]$b.papel)) { Send-Json $Ctx 400 @{ erro = 'Papel invalido.' }; return }
    $origem = if ([string]$b.origem -eq 'ad') { 'ad' } else { 'local' }
    if ($origem -eq 'local') { $err = Test-NewPassword ([string]$b.senha); if ($err) { Send-Json $Ctx 400 @{ erro = $err }; return } }
    $users = Get-Users
    if ($users.usuarios | Where-Object { $_.usuario -eq $b.usuario }) { Send-Json $Ctx 400 @{ erro = 'Usuario ja existe.' }; return }
    $nome = [string]$b.nome; if (-not $nome) { $nome = [string]$b.usuario }
    $users.usuarios = @($users.usuarios) + [pscustomobject]@{
      usuario = [string]$b.usuario; nome = $nome.Substring(0, [math]::Min(60, $nome.Length)); papel = [string]$b.papel; origem = $origem
      ativo = $true; hash = $(if ($origem -eq 'local') { New-PasswordHash ([string]$b.senha) } else { $null }); criado = (Get-Date -Format s) }
    Save-Users $users
    Write-Audit $who $ip 'USUARIO_CRIADO' "usuario=$($b.usuario) papel=$($b.papel) origem=$origem"
    $aviso = if ($origem -eq 'ad' -and -not ((Get-AdConfig) -and (Get-AdConfig).ativo)) { ' Ative o login pelo AD em Conta > Login pelo AD para ele conseguir entrar.' } else { '' }
    Send-Json $Ctx 200 @{ ok = $true; msg = "Usuario '$($b.usuario)' criado$(if ($origem -eq 'ad') { ' (senha do dominio)' }).$aviso" }; return
  }
  if ($path -match '^/api/usuarios/([A-Za-z0-9._-]{3,32})$') {
    $alvo = $Matches[1]
    $users = Get-Users
    $u = $users.usuarios | Where-Object { $_.usuario -eq $alvo } | Select-Object -First 1
    if (-not $u) { Send-Json $Ctx 404 @{ erro = 'Usuario inexistente.' }; return }
    # pelo menos um admin LOCAL ativo: se o AD cair, alguem ainda entra
    $outrosAdmins = @($users.usuarios | Where-Object { $_.usuario -ne $alvo -and $_.papel -eq 'admin' -and $_.ativo -and $_.origem -ne 'ad' }).Count

    if ($method -eq 'PUT') {
      $b = Read-Body $Ctx
      if ($b.papel -and -not $RoleRank.ContainsKey([string]$b.papel)) { Send-Json $Ctx 400 @{ erro = 'Papel invalido.' }; return }
      $novaOrigem = if ($b.origem -in @('ad', 'local')) { [string]$b.origem } elseif ($u.origem -eq 'ad') { 'ad' } else { 'local' }
      $vaiPerderAdmin = ($u.papel -eq 'admin') -and ($u.origem -ne 'ad') -and (($b.papel -and $b.papel -ne 'admin') -or ($null -ne $b.ativo -and -not $b.ativo) -or $novaOrigem -eq 'ad')
      if ($vaiPerderAdmin -and $outrosAdmins -eq 0) { Send-Json $Ctx 400 @{ erro = 'Precisa existir pelo menos um admin local ativo (para entrar mesmo com o AD fora do ar).' }; return }
      if ($novaOrigem -eq 'ad' -and $b.senha) { Send-Json $Ctx 400 @{ erro = 'Usuario do AD nao tem senha no Scry: a senha e a do dominio.' }; return }
      if ($novaOrigem -eq 'local' -and $u.origem -eq 'ad' -and -not $b.senha) { Send-Json $Ctx 400 @{ erro = 'Para passar a usar senha local, informe a nova senha.' }; return }
      if ($b.nome)  { $u.nome = ([string]$b.nome).Substring(0, [math]::Min(60, ([string]$b.nome).Length)) }
      if ($b.papel) { $u.papel = [string]$b.papel }
      if ($null -ne $b.ativo) { $u.ativo = [bool]$b.ativo }
      if ($b.senha) {
        $err = Test-NewPassword ([string]$b.senha); if ($err) { Send-Json $Ctx 400 @{ erro = $err }; return }
        $u.hash = New-PasswordHash ([string]$b.senha)
      }
      if ($novaOrigem -eq 'ad') { $u.hash = $null }
      $u | Add-Member -NotePropertyName origem -NotePropertyValue $novaOrigem -Force
      Save-Users $users
      Remove-UserSessions $alvo          # forca novo login com as permissoes novas
      Write-Audit $who $ip 'USUARIO_ALTERADO' "usuario=$alvo papel=$($u.papel) ativo=$($u.ativo) origem=$novaOrigem senhaTrocada=$([bool]$b.senha)"
      Send-Json $Ctx 200 @{ ok = $true; msg = "Usuario '$alvo' atualizado." }; return
    }
    if ($method -eq 'DELETE') {
      if ($alvo -eq $who) { Send-Json $Ctx 400 @{ erro = 'Voce nao pode excluir o proprio usuario.' }; return }
      if ($u.papel -eq 'admin' -and $u.origem -ne 'ad' -and $outrosAdmins -eq 0) { Send-Json $Ctx 400 @{ erro = 'Precisa existir pelo menos um admin local ativo (para entrar mesmo com o AD fora do ar).' }; return }
      $users.usuarios = @($users.usuarios | Where-Object { $_.usuario -ne $alvo })
      Save-Users $users
      Remove-UserSessions $alvo
      Write-Audit $who $ip 'USUARIO_EXCLUIDO' "usuario=$alvo"
      Send-Json $Ctx 200 @{ ok = $true; msg = "Usuario '$alvo' excluido." }; return
    }
  }

  Send-Json $Ctx 404 @{ erro = 'Rota inexistente.' }
}

# ---------------------------------------------------------------- loop principal
# sem usuario cadastrado: sobe em modo de configuracao (assistente web com codigo de uso unico)
$script:SetupPending = Test-SetupPending

$DiagFile = Join-Path $ManagerDir 'diag.log'
function Write-Diag([string]$Text) {
  try {
    if ((Test-Path $DiagFile) -and (Get-Item $DiagFile).Length -gt 2MB) { Move-Item $DiagFile "$DiagFile.1" -Force }
    [IO.File]::AppendAllText($DiagFile, "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $Text`r`n")
  } catch {}
}
# Rodizio no laco principal: um erro nunca derruba o servidor (registra cada erro novo uma vez)
function Invoke-RotationSafe {
  try { Invoke-RotationTick } catch {
    $em = "$($_.Exception.Message) (linha $($_.InvocationInfo.ScriptLineNumber))"
    if ($Rot.erro -ne $em) { Write-Diag "RODIZIO erro: $em" }
    $Rot.erro = $em; Reset-Rotation
  }
}
function Get-MemMB { [math]::Round([Diagnostics.Process]::GetCurrentProcess().PrivateMemorySize64 / 1MB) }

# Protecao: se o processo passar do limite, sai com erro; a tarefa agendada (repeticao a cada 5 min) sobe de novo.
function Test-Health {
  $mb = Get-MemMB
  if ($mb -gt $MaxMemMB) {
    Write-Audit "sistema" "local" "REINICIO_MEMORIA" "${mb}MB > ${MaxMemMB}MB"
    Write-Diag "REINICIO_MEMORIA ${mb}MB"
    try { $listener.Stop() } catch {}
    [Environment]::Exit(1)       # encerra tambem o runspace do worker
  }
  # monitores mudaram (layout.json com outra quantidade de blocos): reinicia para usar a parede nova
  if (((Get-Date) - $script:LayoutCheck).TotalSeconds -ge 30) {
    $script:LayoutCheck = Get-Date
    $k = Get-LayoutPanelCount
    if ($k -ne $PanelCount) {
      Write-Audit "sistema" "local" "PAREDE_REDIMENSIONADA" "paineis $PanelCount -> $k (monitores do Windows mudaram)"
      Write-Diag "REINICIO_LAYOUT paineis $PanelCount -> $k"
      try { $listener.Stop() } catch {}
      [Environment]::Exit(1)
    }
  }
  if ($WorkerHandle -and $WorkerHandle.IsCompleted) {
    Write-Diag "worker parou: $($WorkerPs.Streams.Error | Select-Object -First 1) - reiniciando"
    Start-Worker
  }
}

$extras = @($ExtraPrefixes -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$listener = New-Object Net.HttpListener
foreach ($p in @($Prefix) + $extras) { $listener.Prefixes.Add($p) }
try { $listener.Start() }
catch {
  # algum prefixo extra (80/8443) ocupado por outro programa: sobe so com o principal
  Write-Diag "AVISO prefixos extras recusados ($($extras -join ', ')): $($_.Exception.Message) - seguindo so com $Prefix"
  try { $listener.Close() } catch {}
  $listener = New-Object Net.HttpListener
  $listener.Prefixes.Add($Prefix)
  $listener.Start()
}
# pausa sobrevive a reinicios do gerenciador e do PC
if (Test-Path $PauseFile) { try { $Cache['pausa'] = Read-JsonFile $PauseFile } catch {} }
try { Update-SitesCache (Get-Sites) } catch {}
try { $c0 = Get-Config; Update-MosaicCache (Get-Mosaic $c0); Update-ManutCache $c0; Update-EmptyCache $c0; Update-RotCache $c0 } catch { Write-Diag "AVISO paineis.json ilegivel: $($_.Exception.Message)" }
# reinicios por memoria nas ultimas 24 h (para o /api/saude)
try {
  $lim = (Get-Date).AddHours(-24).ToString('yyyy-MM-dd HH:mm:ss')
  $linhas = @(foreach ($f in "$DiagFile.1", $DiagFile) { if (Test-Path $f) { [IO.File]::ReadAllLines($f) } })
  $Cache['reinicios24h'] = @($linhas | Where-Object { $_ -match '^(\S+ \S+) REINICIO_MEMORIA' -and $Matches[1] -ge $lim }).Count
  $linhas = $null
} catch { $Cache['reinicios24h'] = 0 }
Start-Worker
Write-Host "NOC Manager ouvindo em $Prefix (Ctrl+C para sair)"
Write-Audit "sistema" "local" "SERVIDOR_INICIADO" "$Prefix v$Version"
if ($script:SetupPending) { Write-Diag "MODO_CONFIGURACAO: nenhum usuario; assistente web ativo (codigo: NocManager.ps1 -NovoCodigo)" }
Write-Diag "SERVIDOR_INICIADO v$Version mem=$(Get-MemMB)MB prefixos=$($listener.Prefixes -join ', ') oficial=$PublicUrl redes=$AllowFrom"

try {
  $pending = $null
  while ($listener.IsListening) {
    if (-not $pending) { $pending = $listener.GetContextAsync() }
    if (-not $pending.Wait(5000)) { Test-Health; Invoke-RotationSafe; Invoke-GrafanaOrgSafe; continue }     # sem requisicao: saude e rodizio
    $ctx = $pending.Result; $pending = $null
    if (-not (Test-IpAllowed $ctx.Request.RemoteEndPoint.Address)) {
      try {
        $deny = [Text.Encoding]::UTF8.GetBytes('Scry: acesso permitido somente pela rede interna.')
        $ctx.Response.StatusCode = 403; $ctx.Response.ContentType = 'text/plain; charset=utf-8'
        $ctx.Response.OutputStream.Write($deny, 0, $deny.Length)
      } catch {}
      try { $ctx.Response.Close() } catch {}
      Write-Diag "BLOQUEADO (fora da rede interna) $($ctx.Request.RemoteEndPoint) $($ctx.Request.HttpMethod) $($ctx.Request.RawUrl)"
      continue
    }
    $sw = [Diagnostics.Stopwatch]::StartNew(); $m0 = Get-MemMB
    $Cache['_req'] = @{ p = "$($ctx.Request.HttpMethod) $($ctx.Request.RawUrl) de $($ctx.Request.RemoteEndPoint)"; t = Get-Date; logado = $false }
    try {
      Invoke-Route $ctx
    } catch {
      try { Send-Json $ctx 500 @{ erro = "Erro interno: $($_.Exception.Message)" } } catch {}
    } finally {
      try { $ctx.Response.Close() } catch {}
      $Cache.Remove('_req')
    }
    $dm = (Get-MemMB) - $m0
    if ($sw.ElapsedMilliseconds -gt 2000 -or $dm -gt 50) {
      Write-Diag ("LENTO {0} {1} {2}ms mem+{3}MB total={4}MB" -f $ctx.Request.HttpMethod, $ctx.Request.Url.AbsolutePath, $sw.ElapsedMilliseconds, $dm, (Get-MemMB))
    }
    # limpeza simples de sessoes expiradas
    foreach ($k in @($Sessions.Keys)) { if ($Sessions[$k].exp -lt (Get-Date)) { $Sessions.Remove($k) } }
    Test-Health
    Invoke-RotationSafe
    Invoke-GrafanaOrgSafe
  }
} finally {
  $listener.Stop()
}
