param(
  [Parameter(Mandatory = $true)]
  [string]$ReleaseDirectory
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

# Pin the upstream source: never build a moving main branch in a release.
$UpstreamCommit = "48228f9277d10067fcc231de68938d838c485694"
$SourceDirectory = Join-Path $env:RUNNER_TEMP "notdev-edition2-proxy-core-$UpstreamCommit"
$ReleaseDirectory = [System.IO.Path]::GetFullPath($ReleaseDirectory)
$Output = Join-Path $ReleaseDirectory "NotDev-Proxy.exe"

if (!(Get-Command git -ErrorAction SilentlyContinue)) {
  throw "Git is required to fetch the pinned NotDev proxy core source."
}
if (!(Get-Command go -ErrorAction SilentlyContinue)) {
  throw "Go is required to build the NotDev proxy core."
}

Remove-Item -LiteralPath $SourceDirectory -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force $ReleaseDirectory | Out-Null

git clone --filter=blob:none --no-checkout https://github.com/armanlife/arman-vpn-client.git $SourceDirectory
if ($LASTEXITCODE -ne 0) { throw "Could not clone the NotDev proxy core source." }

git -C $SourceDirectory fetch --depth 1 origin $UpstreamCommit
if ($LASTEXITCODE -ne 0) { throw "Could not fetch pinned NotDev proxy core commit $UpstreamCommit." }

git -C $SourceDirectory checkout --detach FETCH_HEAD
if ($LASTEXITCODE -ne 0) { throw "Could not check out the pinned NotDev proxy core source." }

$actualCommit = (git -C $SourceDirectory rev-parse HEAD).Trim()
if ($actualCommit -ne $UpstreamCommit) {
  throw "NotDev proxy core source mismatch. Expected $UpstreamCommit, got $actualCommit."
}

# Patch the upstream account store so OAuth tokens and stored passwords are
# encrypted with the current Windows user's DPAPI key at rest.
$patchDirectory = Join-Path $PSScriptRoot "..\patches\firefox-core"
$securefileDirectory = Join-Path $SourceDirectory "core/internal/securefile"
Copy-Item -Path (Join-Path $patchDirectory "protected.go") -Destination $securefileDirectory -Force
Copy-Item -Path (Join-Path $patchDirectory "dpapi_windows.go") -Destination $securefileDirectory -Force
Copy-Item -Path (Join-Path $patchDirectory "dpapi_other.go") -Destination $securefileDirectory -Force
Copy-Item -Path (Join-Path $patchDirectory "dpapi_windows_test.go") -Destination $securefileDirectory -Force

function Replace-ExactlyOnce([string]$Source, [string]$Old, [string]$New, [string]$Label) {
  $count = ([regex]::Matches($Source, [regex]::Escape($Old))).Count
  if ($count -ne 1) { throw "Expected exactly one $Label patch location, found $count." }
  return $Source.Replace($Old, $New)
}

$storePath = Join-Path $SourceDirectory "core/internal/accounts/store.go"
$storeContent = Get-Content -LiteralPath $storePath -Raw
$oldRead = 'data, err := os.ReadFile(filepath.Join(s.dir, id, credentialsFileName))'
$newRead = 'data, err := securefile.ReadProtected(filepath.Join(s.dir, id, credentialsFileName))'
$storeContent = Replace-ExactlyOnce $storeContent $oldRead $newRead "OAuth token read"
Set-Content -LiteralPath $storePath -Value $storeContent -NoNewline -Encoding utf8

$passwordPath = Join-Path $SourceDirectory "core/internal/accounts/password.go"
$passwordContent = Get-Content -LiteralPath $passwordPath -Raw
$passwordContent = Replace-ExactlyOnce $passwordContent $oldRead $newRead "stored-password read"
$oldWrite = 'securefile.WritePrivate(filepath.Join(s.dir, id, credentialsFileName),'
$newWrite = 'securefile.WriteProtected(filepath.Join(s.dir, id, credentialsFileName),'
$passwordContent = Replace-ExactlyOnce $passwordContent $oldWrite $newWrite "credentials write"
Set-Content -LiteralPath $passwordPath -Value $passwordContent -NoNewline -Encoding utf8

# Encrypt the complete core config as well: it contains the Cloudflare Worker
# URL and secret. The DPAPI wrapper transparently migrates existing plaintext.
$configPath = Join-Path $SourceDirectory "core/internal/config/config.go"
$configContent = Get-Content -LiteralPath $configPath -Raw
$configContent = Replace-ExactlyOnce $configContent 'data, err := os.ReadFile(path)' 'data, err := securefile.ReadProtected(path)' "core config read"
$configContent = Replace-ExactlyOnce $configContent 'securefile.WritePrivate(path+".corrupt", data)' 'securefile.WriteProtected(path+".corrupt", data)' "corrupt config backup"
$configContent = Replace-ExactlyOnce $configContent 'securefile.WritePrivate(path, append(data,' 'securefile.WriteProtected(path, append(data,' "core config write"
$configContent = Replace-ExactlyOnce $configContent 'DefaultDashboardListen        = "127.0.0.1:10820"' 'DefaultDashboardListen        = "127.0.0.1:11820"' "default dashboard port"
$configContent = Replace-ExactlyOnce $configContent 'APIRelayEnabled:    true,' 'APIRelayEnabled:    false,' "relay disabled by default"
$configContent = Replace-ExactlyOnce $configContent 'func Default() Config {' 'func Default() Config {
	dashboardListen := DefaultDashboardListen
	if listen := strings.TrimSpace(os.Getenv("NOTDEV_FIREFOX_DASHBOARD_LISTEN")); listen != "" { dashboardListen = listen }' "default dashboard environment override"
$configContent = Replace-ExactlyOnce $configContent 'Listen:  DefaultDashboardListen,' 'Listen:  dashboardListen,' "default dashboard listen field"
$configContent = Replace-ExactlyOnce $configContent 'if cfg.Version > CurrentVersion {' 'if listen := strings.TrimSpace(os.Getenv("NOTDEV_FIREFOX_DASHBOARD_LISTEN")); listen != "" { cfg.Dashboard.Listen = listen; rewrite = true }
	if cfg.Version > CurrentVersion {' "dashboard port override"
Set-Content -LiteralPath $configPath -Value $configContent -NoNewline -Encoding utf8

# Add a dedicated DPAPI-protected relay secret and use header-only transport.
$networkConfigPath = Join-Path $SourceDirectory "core/internal/config/config.go"
$networkConfigContent = Get-Content -LiteralPath $networkConfigPath -Raw
$newNetworkField = 'APIRelay string `json:"api_relay"`' + [Environment]::NewLine + [char]9 + 'APIRelaySecret string `json:"api_relay_secret,omitempty"`'
$networkConfigContent = Replace-ExactlyOnce $networkConfigContent 'APIRelay string `json:"api_relay"`' $newNetworkField "dedicated relay secret config field"
Set-Content -LiteralPath $networkConfigPath -Value $networkConfigContent -NoNewline -Encoding utf8

$networkPath = Join-Path $SourceDirectory "core/internal/service/network.go"
$networkContent = Get-Content -LiteralPath $networkPath -Raw
$networkContent = Replace-ExactlyOnce $networkContent '&relayTransport{relay: relay, base: newRelayTLSFallback(base, n, relay.Hostname(), dialer.DialContext, nil)}' '&relayTransport{relay: relay, secret: n.APIRelaySecret, base: newRelayTLSFallback(base, n, relay.Hostname(), dialer.DialContext, nil)}' "relay secret transport configuration"
$oldRelayStruct = @'
type relayTransport struct {
	relay *url.URL
	base  http.RoundTripper
}
'@
$newRelayStruct = @'
type relayTransport struct {
	relay  *url.URL
	secret string
	base   http.RoundTripper
}
'@
$networkContent = Replace-ExactlyOnce $networkContent $oldRelayStruct $newRelayStruct "relay transport secret field"
$oldRoundTrip = @'
	target := *t.relay
	query := target.Query()
	query.Set("url", req.URL.String())
	target.RawQuery = query.Encode()
	out := req.Clone(req.Context())
	out.URL = &target
	out.Host = ""
'@
$newRoundTrip = @'
	target := *t.relay
	target.Path = strings.TrimRight(target.Path, "/") + "/v1/relay"
	target.RawPath = ""
	target.RawQuery = ""
	target.Fragment = ""
	out := req.Clone(req.Context())
	out.URL = &target
	out.Host = ""
	out.Header.Set("X-Relay-Secret", t.secret)
	out.Header.Set("X-Relay-Target", req.URL.String())
'@
$networkContent = Replace-ExactlyOnce $networkContent $oldRoundTrip $newRoundTrip "header-only relay request"
Set-Content -LiteralPath $networkPath -Value $networkContent -NoNewline -Encoding utf8

$relayTestPath = Join-Path $SourceDirectory "core/internal/service/relay_test.go"
$relayTestContent = Get-Content -LiteralPath $relayTestPath -Raw
$oldRelaySetting = 'APIRelay: "https://relay.example/?secret=k"'
$relaySettingCount = ([regex]::Matches($relayTestContent, [regex]::Escape($oldRelaySetting))).Count
if ($relaySettingCount -ne 2) { throw "Expected two relay config test settings, found $relaySettingCount." }
$relayTestContent = $relayTestContent.Replace($oldRelaySetting, 'APIRelay: "https://relay.example", APIRelaySecret: "k"')
$relayTestContent = Replace-ExactlyOnce $relayTestContent 'target, key, method, header, body string' 'path, target, key, method, header, body string' "relay test capture fields"
$relayTestContent = Replace-ExactlyOnce $relayTestContent 'got.target, got.key = r.URL.Query().Get("url"), r.URL.Query().Get("secret")' 'got.path, got.target, got.key = r.URL.Path, r.Header.Get("X-Relay-Target"), r.Header.Get("X-Relay-Secret")' "relay test header capture"
$relayTestContent = Replace-ExactlyOnce $relayTestContent 'base, _ := url.Parse(relay.URL + "/relay.php?secret=s3")' 'base, _ := url.Parse(relay.URL)' "relay test base URL"
$oldTestTransport = 'rt := &relayTransport{relay: base, base: relay.Client().Transport}'
$testTransportCount = ([regex]::Matches($relayTestContent, [regex]::Escape($oldTestTransport))).Count
if ($testTransportCount -ne 2) { throw "Expected two relay transport test literals, found $testTransportCount." }
$relayTestContent = $relayTestContent.Replace($oldTestTransport, 'rt := &relayTransport{relay: base, secret: "s3", base: relay.Client().Transport}')
$relayTestContent = Replace-ExactlyOnce $relayTestContent 'if got.target != "https://vpn.mozilla.org/api/v1/fpn/token?a=1&b=2" || got.key != "s3" {' 'if got.path != "/v1/relay" || got.target != "https://vpn.mozilla.org/api/v1/fpn/token?a=1&b=2" || got.key != "s3" {' "relay header assertion"
$relayTestContent = Replace-ExactlyOnce $relayTestContent 'io.WriteString(w, "relayed "+r.URL.Query().Get("url")+" "+string(body))' 'io.WriteString(w, "relayed "+r.Header.Get("X-Relay-Target")+" "+string(body))' "fallback target header"
$relayTestContent = Replace-ExactlyOnce $relayTestContent 'base, _ := url.Parse(relay.URL + "/?secret=k")' 'base, _ := url.Parse(relay.URL)' "fallback relay base URL"
$relayTestContent = Replace-ExactlyOnce $relayTestContent 'relay: &relayTransport{relay: base, base: relay.Client().Transport}' 'relay: &relayTransport{relay: base, secret: "k", base: relay.Client().Transport}' "fallback relay secret"
Set-Content -LiteralPath $relayTestPath -Value $relayTestContent -NoNewline -Encoding utf8

$configTestPath = Join-Path $SourceDirectory "core/internal/config/config_test.go"
$configTestContent = Get-Content -LiteralPath $configTestPath -Raw
$oldImport = '"testing"'
$newImport = '"testing"' + [Environment]::NewLine + [Environment]::NewLine + '"github.com/armanlife/arman-vpn-client/core/internal/securefile"'
$configTestContent = Replace-ExactlyOnce $configTestContent $oldImport $newImport "config test securefile import"
$rawRead = 'data, _ := os.ReadFile(path)'
$rawReadCount = ([regex]::Matches($configTestContent, [regex]::Escape($rawRead))).Count
if ($rawReadCount -ne 2) { throw "Expected two config test raw reads, found $rawReadCount." }
$configTestContent = $configTestContent.Replace($rawRead, 'data, _ := securefile.ReadProtected(path)')
$configTestContent = Replace-ExactlyOnce $configTestContent 'kept, err := os.ReadFile(path + ".corrupt")' 'kept, err := securefile.ReadProtected(path + ".corrupt")' "corrupt config test read"
# NotDev keeps a configured relay address but does not use it until the
# user explicitly enables the personal relay.
$configTestContent = Replace-ExactlyOnce $configTestContent 'func TestRelayEnabledByDefault(t *testing.T) {' 'func TestRelayDisabledByDefault(t *testing.T) {' "NotDev relay default test name"
$configTestContent = Replace-ExactlyOnce $configTestContent 'if cfg.Network.APIRelayInUse() != "https://relay.example/" {' 'if cfg.Network.APIRelayEnabled || cfg.Network.APIRelayInUse() != "" || cfg.Network.APIRelay != "https://relay.example/" {' "relay disabled-by-default assertion"
$configTestContent = Replace-ExactlyOnce $configTestContent 'a relay without the switch must stay in use: %+v' 'a configured relay must remain saved but disabled by default: %+v' "relay default assertion message"
$configTestContent = Replace-ExactlyOnce $configTestContent 'cfg.Network.APIRelayEnabled = false' 'cfg.Network.APIRelayEnabled = true
	if cfg.Network.APIRelayInUse() != "https://relay.example/" {
		t.Fatalf("an explicitly enabled relay must be in use: %+v", cfg.Network)
	}
	cfg.Network.APIRelayEnabled = false' "explicit relay enable assertion"
Set-Content -LiteralPath $configTestPath -Value $configTestContent -NoNewline -Encoding utf8

$passwordTestPath = Join-Path $SourceDirectory "core/internal/accounts/password_test.go"
$passwordTestContent = Get-Content -LiteralPath $passwordTestPath -Raw
$passwordTestContent = Replace-ExactlyOnce $passwordTestContent $oldImport $newImport "account test securefile import"
$passwordTestContent = Replace-ExactlyOnce $passwordTestContent 'raw, err := os.ReadFile(filepath.Join(dir, "accounts", acc.ID, "credentials.json"))' 'raw, err := securefile.ReadProtected(filepath.Join(dir, "accounts", acc.ID, "credentials.json"))' "account credentials test read"
Set-Content -LiteralPath $passwordTestPath -Value $passwordTestContent -NoNewline -Encoding utf8

$goModPath = Join-Path $SourceDirectory "core/go.mod"
$goMod = Get-Content -LiteralPath $goModPath -Raw
$goVersion = [regex]::Match($goMod, '(?m)^go\s+(\d+\.\d+(?:\.\d+)?)\s*$')
if (!$goVersion.Success) { throw "Could not read the Go version from the pinned NotDev proxy core go.mod." }

# Let Go select/download the exact toolchain required by the pinned module.
$env:GOTOOLCHAIN = "go$($goVersion.Groups[1].Value)"
$env:GOOS = "windows"
$env:GOARCH = "amd64"
$env:CGO_ENABLED = "0"

Push-Location (Join-Path $SourceDirectory "core")
try {
  go version
  go test -mod=readonly ./internal/securefile ./internal/accounts ./internal/config ./internal/service
  if ($LASTEXITCODE -ne 0) { throw "Firefox VPN DPAPI storage tests failed." }
  go build -mod=readonly -trimpath -buildvcs=false -ldflags="-s -w -X github.com/armanlife/arman-vpn-client/core/internal/version.Current=1.0.20" -o $Output ./cmd/arman-vpn-core
  if ($LASTEXITCODE -ne 0) { throw "NotDev proxy core build failed." }
} finally {
  Pop-Location
}

if (!(Test-Path -LiteralPath $Output) -or (Get-Item -LiteralPath $Output).Length -lt 1MB) {
  throw "NotDev proxy core executable is missing or unexpectedly small: $Output"
}

$versionOutput = (& $Output -version 2>&1 | Out-String).Trim()
if ($LASTEXITCODE -ne 0 -or !$versionOutput) {
  throw "The built NotDev proxy core failed its version check."
}

$licenseSource = Join-Path $SourceDirectory "LICENSE"
if (!(Test-Path -LiteralPath $licenseSource)) {
  throw "The upstream GPL-3.0 license file is missing."
}
Copy-Item -LiteralPath $licenseSource -Destination (Join-Path $ReleaseDirectory "LICENSE-NotDev-Proxy.txt") -Force
@"
NotDev proxy core source: https://github.com/armanlife/arman-vpn-client
Pinned upstream commit: $UpstreamCommit
NotDev modification: Windows DPAPI encryption for config.json and account credentials
DPAPI patch sources: patches/firefox-core in the NotDev source repository
"@ | Set-Content -LiteralPath (Join-Path $ReleaseDirectory "NOTDEV-PROXY-SOURCE.txt") -Encoding utf8

Write-Host "Built NotDev proxy core $versionOutput from pinned commit $UpstreamCommit."
Write-Host "Output: $Output"
