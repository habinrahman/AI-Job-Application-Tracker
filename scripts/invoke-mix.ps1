<#
.SYNOPSIS
  Runs Mix with Hex/Rebar TLS pointed at the project cacert.pem.

  Some terminals inherit HEX_CACERTS_PATH=C:\Windows\System32\curl-ca-bundle.crt
  (missing file). This script overrides it for the Mix process.
#>
$ErrorActionPreference = "Stop"
$ProjectRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$Cert = Join-Path $ProjectRoot "cacert.pem"
if (-not (Test-Path $Cert)) {
  Write-Error "Missing $Cert — place Mozilla cacert.pem in the project root."
}
$env:HEX_CACERTS_PATH = $Cert
$env:SSL_CERT_FILE = $Cert
Remove-Item Env:\CURL_CA_BUNDLE -ErrorAction SilentlyContinue
Set-Location $ProjectRoot
& mix @args
exit $LASTEXITCODE
