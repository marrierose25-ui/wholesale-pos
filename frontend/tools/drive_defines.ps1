# The Google client of the daily Drive backup, for the build scripts here.
#
# Put the file that Google lets you download for the client in the frontend
# folder as drive_client.json. Git ignores it: never commit it, never send it.
# Without it the build has no Google Drive setting.
function Get-DriveDefines([string]$AppDir) {
    $file = Join-Path $AppDir 'drive_client.json'
    if (-not (Test-Path $file)) {
        Write-Warning 'No drive_client.json: this build has no Google Drive backup.'
        return @()
    }
    $client = (Get-Content $file -Raw | ConvertFrom-Json).installed
    if (-not $client.client_id -or -not $client.client_secret) {
        throw 'drive_client.json is not the file of a "TVs and Limited Input devices" client.'
    }
    return @(
        "--dart-define=DRIVE_CLIENT_ID=$($client.client_id)",
        "--dart-define=DRIVE_CLIENT_SECRET=$($client.client_secret)"
    )
}
