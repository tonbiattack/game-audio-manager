$ErrorActionPreference = 'Stop'

# The privacy policy is kept at the repository root for GitHub visitors and copied
# under docs/ so that GitHub Pages publishes it. Two copies drift silently, and a
# stale policy is a Store submission problem, so pin them together here.

$repositoryPath = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$rootCopy = Join-Path $repositoryPath 'PRIVACY.md'
$publishedCopy = Join-Path $repositoryPath 'docs\PRIVACY.md'

if (-not (Test-Path -LiteralPath $rootCopy -PathType Leaf)) { throw 'PRIVACY.md must exist at the repository root.' }
if (-not (Test-Path -LiteralPath $publishedCopy -PathType Leaf)) { throw 'docs/PRIVACY.md must exist so the Pages site can publish it.' }

function Get-NormalizedText([string]$path) {
    # Line endings differ between checkouts; compare the content itself.
    return ((Get-Content -Raw -LiteralPath $path) -replace "`r`n", "`n").TrimEnd()
}

$rootText = Get-NormalizedText $rootCopy
$publishedText = Get-NormalizedText $publishedCopy

if ($rootText -ne $publishedText) {
    throw 'PRIVACY.md and docs/PRIVACY.md have diverged. Update both so the published policy matches the repository copy.'
}

$pagesUrl = 'https://tonbiattack.github.io/game-audio-manager/PRIVACY.html'
foreach ($doc in @('docs\store-listing.md', 'docs\store-submission.md')) {
    $docPath = Join-Path $repositoryPath $doc
    $docText = Get-Content -Raw -LiteralPath $docPath
    if ($docText -notmatch [regex]::Escape($pagesUrl)) {
        throw "$doc must point the Store submission at the published privacy policy ($pagesUrl)."
    }
}

Write-Host 'PASS: privacy policy tests'
