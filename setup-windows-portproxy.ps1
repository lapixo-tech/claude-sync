# PASO 2 (correr EN WINDOWS, PowerShell COMO ADMINISTRADOR, una sola vez)
#
# WSL2 usa red NAT: su IP (172.19.x.x) no es alcanzable desde la LAN. Este
# script publica el sshd de WSL en la IP LAN de Windows para que el notebook
# pueda conectarse.
#
#   notebook  ->  10.65.20.10:2222 (Windows)  ->  127.0.0.1:2222  ->  WSL sshd
#
# El salto a 127.0.0.1 aprovecha el localhostForwarding que WSL2 ya hace solo,
# asi que esta regla NO se rompe cuando WSL cambia de IP interna al reiniciar.
#
# Se eligio portproxy en vez de networkingMode=mirrored porque este equipo
# tiene OpenVPN, Tailscale y varios switches Hyper-V, y el modo espejado
# suele romper ese tipo de configuraciones.
#
# Volver a correrlo si cambia la IP LAN de Windows.

#Requires -RunAsAdministrator

$ErrorActionPreference = 'Stop'
$Port = 2222
$RuleName = 'WSL claude-sync SSH'

Write-Host '==> Detectando la IP LAN de Windows' -ForegroundColor Cyan
$ip = (Get-NetIPAddress -AddressFamily IPv4 |
       Where-Object { $_.IPAddress -like '10.65.20.*' -and $_.IPAddress -ne '10.65.20.1' } |
       Select-Object -First 1).IPAddress

if (-not $ip) {
    Write-Host 'No se encontro una IP en 10.65.20.0/24. IPs disponibles:' -ForegroundColor Red
    Get-NetIPAddress -AddressFamily IPv4 |
        Where-Object { $_.IPAddress -notlike '169.254.*' -and $_.IPAddress -ne '127.0.0.1' } |
        Format-Table InterfaceAlias, IPAddress -AutoSize
    throw 'Edita el script y fija $ip a mano.'
}
Write-Host "    IP LAN: $ip"

Write-Host '==> Limpiando reglas previas' -ForegroundColor Cyan
netsh interface portproxy delete v4tov4 listenport=$Port listenaddress=$ip 2>$null | Out-Null
Get-NetFirewallRule -DisplayName $RuleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule

Write-Host "==> Publicando ${ip}:${Port} -> 127.0.0.1:${Port}" -ForegroundColor Cyan
netsh interface portproxy add v4tov4 `
    listenaddress=$ip listenport=$Port `
    connectaddress=127.0.0.1 connectport=$Port

Write-Host '==> Abriendo el firewall (solo desde la subred local)' -ForegroundColor Cyan
New-NetFirewallRule -DisplayName $RuleName `
    -Direction Inbound -Action Allow -Protocol TCP -LocalPort $Port `
    -RemoteAddress 10.65.20.0/24 `
    -Profile Any | Out-Null

Write-Host ''
Write-Host '==> Estado actual' -ForegroundColor Cyan
netsh interface portproxy show v4tov4

Write-Host ''
Write-Host "Listo. Desde el notebook probá:" -ForegroundColor Green
Write-Host "    ssh -p $Port lapi@$ip hostname"
Write-Host ''
Write-Host 'Nota: WSL tiene que estar corriendo en Windows para que responda.' -ForegroundColor Yellow
Write-Host '      Si esta apagado, abri una terminal WSL o corre: wsl.exe -d Ubuntu -- true'
