# Shared AWS resource names, CLI settings, and checks for setup-pattern.ps1
# and teardown-pattern.ps1. Those scripts load this helper with their profile
# and region parameters. Run setup or teardown directly.

$bucket = 'cd-pattern-via-s3-source-bucket'
$objectKey = 'cd-pattern-via-s3-source.zip'
$user = 'cd-pattern-via-s3-iam-user'
$policyName = 'cd-pattern-via-s3-put-source'
$secretName = 'cd-pattern-via-s3-destination-credentials'
$destination = @('--profile', $DestinationProfile, '--region', $DestinationRegion)
$publisher = @('--profile', $PublisherProfile, '--region', $PublisherRegion)

function Invoke-PatternAws {
    param(
        [string[]]$Context,
        [string[]]$Command,
        [string]$MissingError,
        [switch]$Sensitive
    )

    $ErrorActionPreference = 'Continue'
    $PSNativeCommandUseErrorActionPreference = $false
    $output = & aws @Context @Command --output json --no-cli-pager 2>&1
    $exitCode = $LASTEXITCODE
    $message = $output -join [Environment]::NewLine
    if ($exitCode -ne 0) {
        if ($MissingError -and $message -match "\($MissingError\)") {
            return
        }

        $operation = $Command[0..1] -join ' '
        if ($Sensitive) {
            throw "AWS $operation failed (exit $exitCode)."
        }
        throw "AWS $operation failed (exit $exitCode). $message"
    }
    if ($message) {
        $message | ConvertFrom-Json
    }
}

$identity = Invoke-PatternAws $destination @('sts', 'get-caller-identity')
$bucketArgs = @('--bucket', $bucket, '--expected-bucket-owner', $identity.Account)
$userArgs = @('--user-name', $user)

function Test-PatternBucket {
    $listed = Invoke-PatternAws $destination @('s3api', 'list-buckets', '--prefix', $bucket)
    if ($listed.Buckets.Name -cnotcontains $bucket) {
        return $false
    }

    $bucketLocation = Invoke-PatternAws $destination (@('s3api', 'get-bucket-location') + $bucketArgs)
    $location = $bucketLocation.LocationConstraint
    if (-not $location) {
        $location = 'us-east-1'
    } elseif ($location -eq 'EU') {
        $location = 'eu-west-1'
    }
    if ($location -ne $DestinationRegion) {
        throw "Bucket $bucket is in $location. Use that destination region."
    }
    return $true
}

function Get-PatternUserPolicyNames {
    $inline = Invoke-PatternAws $destination (@('iam', 'list-user-policies') + $userArgs)
    $attached = Invoke-PatternAws $destination (@('iam', 'list-attached-user-policies') + $userArgs)
    $groups = Invoke-PatternAws $destination (@('iam', 'list-groups-for-user') + $userArgs)
    $otherPolicyNames = $inline.PolicyNames | Where-Object { $_ -and $_ -cne $policyName }
    if ($attached.AttachedPolicies -or $groups.Groups -or $otherPolicyNames) {
        throw "IAM user $user has other policies or group memberships. Review them before continuing."
    }
    return $inline.PolicyNames
}
